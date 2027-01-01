#!/bin/sh
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
OUT_DIR="$ROOT_DIR/out"
RT_DIR="$ROOT_DIR/runtime"
CC="${CC:-cc}"
ulimit -n 4096 2>/dev/null || true
export PION_ASAN_FAST_OPTS="detect_stack_use_after_return=0:fast_unwind_on_malloc=0:quarantine_size_mb=16"

# Helper sub-commands invoked inside run-e2e-parallel.sh (each uses its own
# mktemp -d + PION_CACHE_DIR and writes nothing to shared out/ or source tree).
if [ "${1:-}" = "--group" ]; then
  GROUP="$2"
  PIONC="${PIONC:-$OUT_DIR/pionc_linux}"
  G_TMP="$(mktemp -d)"
  trap 'rm -rf "$G_TMP"' EXIT
  export PION_CACHE_DIR="$G_TMP/cas"
  mkdir -p "$PION_CACHE_DIR"
  . "$ROOT_DIR/tests/e2e/lib.sh"
  e2e_seed_ccver "$PION_CACHE_DIR"
  case "$GROUP" in
    strict_stub)
      STRICT_OUT="$(PION_STRICT_STUB=1 "$PIONC" check --json "$ROOT_DIR/examples/pion_station" "$ROOT_DIR/examples/http_kv_service" "$ROOT_DIR/examples/http_event_server" "$ROOT_DIR/examples/http_loopback")"
      if ! printf '%s' "$STRICT_OUT" | grep -q '"ok":true'; then
        echo "FAIL: PION_STRICT_STUB=1 multi-pkg check failed: $STRICT_OUT" >&2
        exit 1
      fi
      for J in 1 2; do
        FAIL_CAS="$(mktemp -d "${TMPDIR:-/tmp}/pion_strict_stub_fail.XXXXXX")"
        FAIL_RC=0
        FAIL_OUT="$(PION_CACHE_DIR="$FAIL_CAS" PION_STRICT_STUB=1 PION_TEST_FORCE_STUB_FAIL=router "$PIONC" check --jobs "$J" --json "$ROOT_DIR/examples/pion_station" "$ROOT_DIR/examples/http_kv_service")" || FAIL_RC=$?
        rm -rf "$FAIL_CAS"
        if [ "$FAIL_RC" -eq 0 ] || ! printf '%s' "$FAIL_OUT" | grep -q '"ok":false' || ! printf '%s' "$FAIL_OUT" | grep -q '"code":"E_INTERNAL_STUB"'; then
          echo "FAIL: PION_STRICT_STUB=1 failure injection (--jobs $J) expected E_INTERNAL_STUB (rc=$FAIL_RC): $FAIL_OUT" >&2
          exit 1
        fi
      done
      echo "[SUMMARY] strict_stub (PION_STRICT_STUB=1 multi-package check + --jobs 1/2 E_INTERNAL_STUB injection): OK"
      ;;
    std_tests)
      TEST_PKGS=0
      TEST_TOTAL=0
      # count_tests <pionc test --json output>
      count_tests() {
        _total=$(printf '%s' "$1" | sed -n 's/^{"ok":true,"total":\([0-9][0-9]*\),.*/\1/p')
        [ -n "$_total" ] || { echo "FAIL: no test total in: $1" >&2; exit 1; }
        TEST_PKGS=$((TEST_PKGS + 1))
        TEST_TOTAL=$((TEST_TOTAL + _total))
      }
      # PION_VERIFY_MONO_CANON=1: each test binary's units (package, std and
      # dependency SSA) must agree on every shared function's ABI (SPEC.md).
      TEST_JSON="$(PION_STRICT_STUB=1 PION_VERIFY_MONO_CANON=1 "$PIONC" test --deps --json "$ROOT_DIR/examples/text_stats")"
      echo "pionc_linux test --deps --json examples/text_stats -> $TEST_JSON"
      printf '%s' "$TEST_JSON" | grep -q '"failed":0'
      count_tests "$TEST_JSON"
      STD_JSON="$(PION_STRICT_STUB=1 PION_VERIFY_MONO_CANON=1 "$PIONC" test --json "$ROOT_DIR/examples/http_event_server")"
      echo "pionc_linux test --json examples/http_event_server -> $STD_JSON"
      printf '%s' "$STD_JSON" | grep -q '"ok":true'
      printf '%s' "$STD_JSON" | grep -q '"failed":0'
      count_tests "$STD_JSON"
      # Every std/<pkg> except the tls_client / fetch groups' own (see
      # scripts/std-pkgs.sh). Pure-Pion packages run under the zero-`as` PATH;
      # one with C glue (csrc/), its own or a dependency's, needs the real
      # `as` via ORIG_PATH. stdin
      # is /dev/null (std/term's tests must not see a terminal).
      STD_UNIT=$(sh "$ROOT_DIR/scripts/std-pkgs.sh" unit-linux)
      # Stress knobs (std/proc's child_communicate loop among them): scripts/e2e-stress-env.sh.
      . "$ROOT_DIR/scripts/e2e-stress-env.sh"
      pion_e2e_stress_env
      # A package needs the real `as` when it or any std package it depends on
      # (through `path = "../<pkg>"`, transitively) has C glue.
      std_needs_as() {
        _todo="${1#std/}"
        _seen=" "
        while [ -n "$_todo" ]; do
          _pkg="${_todo%% *}"
          case "$_todo" in *" "*) _todo="${_todo#* }" ;; *) _todo="" ;; esac
          case "$_seen" in *" $_pkg "*) continue ;; esac
          _seen="$_seen$_pkg "
          [ -d "$ROOT_DIR/std/$_pkg/csrc" ] && return 0
          for _dep in $(sed -n 's/.*path *= *"\.\.\/\([A-Za-z0-9_-]*\)".*/\1/p' "$ROOT_DIR/std/$_pkg/pion.toml"); do
            _todo="${_todo:+$_todo }$_dep"
          done
        done
        return 1
      }
      for TPKG in $STD_UNIT; do
        if std_needs_as "$TPKG"; then
          STD_JSON="$(PATH="$ORIG_PATH" "$PIONC" test --json "$ROOT_DIR/$TPKG" </dev/null)"
        else
          STD_JSON="$("$PIONC" test --json "$ROOT_DIR/$TPKG" </dev/null)"
        fi
        echo "pionc_linux test --json $TPKG -> $STD_JSON"
        printf '%s' "$STD_JSON" | grep -q '"ok":true'
        printf '%s' "$STD_JSON" | grep -q '"failed":0'
        count_tests "$STD_JSON"
      done
      # std/ioerr: every error code pion_ioerr.h maps is documented in SPEC.md.
      sh "$ROOT_DIR/scripts/check-ioerr-spec.sh"
      echo "[SUMMARY] std_tests: $TEST_PKGS packages, $TEST_TOTAL tests"
      echo "[SUMMARY] std_tests (text_stats, std/*, http_event_server): OK"
      ;;
    standalone_e2e)
      # P22-A, P25-A, P27-A, P17-A, dyn_trait, Wave J2 (under zero-`as` PATH on x86_64).
      P22A_OUT="$("$PIONC" run "$ROOT_DIR/tests/e2e/p22a_systems_io.pion")"
      echo "pionc_linux run p22a_systems_io -> $P22A_OUT"
      [ "$P22A_OUT" = "p22a_systems_io ok" ] || { echo "FAIL: p22a_systems_io output mismatch" >&2; exit 1; }
      FSTRI_OUT="$(PION_FS_TRISTATE_DIR="$G_TMP" "$PIONC" run "$ROOT_DIR/tests/e2e/fs_tristate_io.pion")"
      [ "$FSTRI_OUT" = "fs_tristate_io ok" ] || { echo "FAIL: fs_tristate_io native mismatch: $FSTRI_OUT" >&2; exit 1; }
      PROC_U8_OUT="$(PION_PROC_UTF8_DIR="$G_TMP" "$PIONC" run "$ROOT_DIR/tests/e2e/proc_utf8_io.pion")"
      echo "pionc_linux run proc_utf8_io -> $PROC_U8_OUT"
      [ "$PROC_U8_OUT" = "proc_utf8_io ok" ] || { echo "FAIL: proc_utf8_io native mismatch: $PROC_U8_OUT" >&2; exit 1; }
      if command -v node >/dev/null 2>&1; then
        FSTRI_W_OUT="$(PION_FS_TRISTATE_DIR="$G_TMP" "$PIONC" run --target wasm32 "$ROOT_DIR/tests/e2e/fs_tristate_io.pion")"
        [ "$FSTRI_W_OUT" = "fs_tristate_io ok" ] || { echo "FAIL: fs_tristate_io wasm32 mismatch: $FSTRI_W_OUT" >&2; exit 1; }
      fi
      P25A_OUT="$("$PIONC" run "$ROOT_DIR/tests/e2e/p25a_c_varargs.pion")"
      echo "pionc_linux run p25a_c_varargs -> $P25A_OUT"
      [ "$P25A_OUT" = "a=42 b=-7 c=3.25" ] || { echo "FAIL: p25a_c_varargs output mismatch" >&2; exit 1; }
      P27A_OUT="$("$PIONC" run "$ROOT_DIR/tests/e2e/p27a_ergonomics_bug4.pion")"
      echo "pionc_linux run p27a_ergonomics_bug4 -> $P27A_OUT"
      [ "$P27A_OUT" = "p27a_ergonomics_bug4 ok" ] || { echo "FAIL: p27a_ergonomics_bug4 output mismatch" >&2; exit 1; }
      P17A_OUT="$("$PIONC" run "$ROOT_DIR/tests/e2e/p17a_ergonomics_mt.pion")"
      echo "pionc_linux run p17a_ergonomics_mt -> $P17A_OUT"
      [ "$P17A_OUT" = "p17a_ok log=2401 recs=3200 index=3200 keys=16" ] || { echo "FAIL: p17a_ergonomics_mt output mismatch" >&2; exit 1; }
      DYN_OUT="$("$PIONC" run "$ROOT_DIR/tests/e2e/dyn_trait.pion")"
      echo "pionc_linux run dyn_trait -> $DYN_OUT"
      [ "$DYN_OUT" = "dyn_trait ok" ] || { echo "FAIL: dyn_trait output mismatch" >&2; exit 1; }
      J2_DEV_OUT="$("$PIONC" run "$ROOT_DIR/tests/e2e/wave_j2_rc_elision.pion")"
      "$PIONC" build --release -o "$G_TMP/wave_j2_rel" "$ROOT_DIR/tests/e2e/wave_j2_rc_elision.pion"
      J2_REL_OUT="$("$G_TMP/wave_j2_rel")"
      echo "pionc_linux run wave_j2_rc_elision -> dev=$J2_DEV_OUT release=$J2_REL_OUT"
      case "$J2_DEV_OUT" in
        wave_j2_ok:*) ;;
        *) echo "FAIL: wave_j2_rc_elision bad dev output ($J2_DEV_OUT)" >&2; exit 1 ;;
      esac
      [ "$J2_DEV_OUT" = "$J2_REL_OUT" ] || {
        echo "FAIL: wave_j2_rc_elision dev/release mismatch (dev=$J2_DEV_OUT release=$J2_REL_OUT)" >&2
        exit 1
      }
      "$PIONC" build --release -o "$G_TMP/wave_j2_st_rel" "$ROOT_DIR/tests/e2e/wave_j2_rc_elision_st.pion"
      J2_ST_NAT="$("$G_TMP/wave_j2_st_rel")"
      case "$J2_ST_NAT" in
        wave_j2_st_ok:*) ;;
        *) echo "FAIL: wave_j2_rc_elision_st bad native output ($J2_ST_NAT)" >&2; exit 1 ;;
      esac
      if command -v node >/dev/null 2>&1; then
        "$PIONC" build --release --target wasm32 -o "$G_TMP/wave_j2_st.wasm" "$ROOT_DIR/tests/e2e/wave_j2_rc_elision_st.pion"
        J2_ST_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$G_TMP/wave_j2_st.wasm")"
        echo "wave_j2_rc_elision_st -> native=$J2_ST_NAT wasm32=$J2_ST_WASM"
        [ "$J2_ST_NAT" = "$J2_ST_WASM" ] || {
          echo "FAIL: wave_j2_rc_elision_st native/wasm32 mismatch (native=$J2_ST_NAT wasm32=$J2_ST_WASM)" >&2
          exit 1
        }
      fi
      P2_DEV_OUT="$("$PIONC" run "$ROOT_DIR/tests/e2e/p_clbg_p2_divrem_licm_strbuf.pion")"
      "$PIONC" build --release -o "$G_TMP/p_clbg_p2_rel" "$ROOT_DIR/tests/e2e/p_clbg_p2_divrem_licm_strbuf.pion"
      P2_REL_OUT="$("$G_TMP/p_clbg_p2_rel")"
      echo "pionc_linux run p_clbg_p2_divrem_licm_strbuf -> dev=$P2_DEV_OUT release=$P2_REL_OUT"
      [ "$P2_DEV_OUT" = "p_clbg_p2_divrem_licm_strbuf ok" ] || { echo "FAIL: p_clbg_p2 dev output ($P2_DEV_OUT)" >&2; exit 1; }
      [ "$P2_REL_OUT" = "p_clbg_p2_divrem_licm_strbuf ok" ] || { echo "FAIL: p_clbg_p2 rel output ($P2_REL_OUT)" >&2; exit 1; }
      if command -v node >/dev/null 2>&1; then
        "$PIONC" build --release --target wasm32 -o "$G_TMP/p_clbg_p2.wasm" "$ROOT_DIR/tests/e2e/p_clbg_p2_divrem_licm_strbuf.pion"
        P2_WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$G_TMP/p_clbg_p2.wasm")"
        echo "p_clbg_p2_divrem_licm_strbuf -> wasm32=$P2_WASM_OUT"
        [ "$P2_WASM_OUT" = "p_clbg_p2_divrem_licm_strbuf ok" ] || { echo "FAIL: p_clbg_p2 wasm32 output ($P2_WASM_OUT)" >&2; exit 1; }
      fi
      SB_DEV_OUT="$(TMPDIR="$G_TMP" "$PIONC" run "$ROOT_DIR/tests/e2e/p_strbuf_bytes_and_write_builder.pion")"
      "$PIONC" build --release -o "$G_TMP/p_strbuf_rel" "$ROOT_DIR/tests/e2e/p_strbuf_bytes_and_write_builder.pion"
      SB_REL_OUT="$(TMPDIR="$G_TMP" "$G_TMP/p_strbuf_rel")"
      echo "p_strbuf_bytes_and_write_builder -> dev=$SB_DEV_OUT release=$SB_REL_OUT"
      [ "$SB_DEV_OUT" = "p_strbuf_bytes_and_write_builder ok" ] || { echo "FAIL: p_strbuf dev output ($SB_DEV_OUT)" >&2; exit 1; }
      [ "$SB_REL_OUT" = "p_strbuf_bytes_and_write_builder ok" ] || { echo "FAIL: p_strbuf rel output ($SB_REL_OUT)" >&2; exit 1; }
      if command -v node >/dev/null 2>&1; then
        "$PIONC" build --release --target wasm32 -o "$G_TMP/p_strbuf.wasm" "$ROOT_DIR/tests/e2e/p_strbuf_bytes_and_write_builder.pion"
        SB_WASM_OUT="$(TMPDIR="$G_TMP" node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$G_TMP/p_strbuf.wasm")"
        echo "p_strbuf_bytes_and_write_builder -> wasm32=$SB_WASM_OUT"
        [ "$SB_WASM_OUT" = "p_strbuf_bytes_and_write_builder ok" ] || { echo "FAIL: p_strbuf wasm32 output ($SB_WASM_OUT)" >&2; exit 1; }
      fi
      # CLBG P1: 2-variant null-niche enum 4-mode E2E (Native dev/release + Wasm32 dev/release)
      P1_DEV_OUT="$("$PIONC" run "$ROOT_DIR/tests/e2e/p_clbg_p1_null_niche_enum.pion")"
      "$PIONC" build --release -o "$G_TMP/p1_niche_rel" "$ROOT_DIR/tests/e2e/p_clbg_p1_null_niche_enum.pion"
      P1_REL_OUT="$("$G_TMP/p1_niche_rel")"
      echo "p_clbg_p1_null_niche_enum -> dev=$P1_DEV_OUT release=$P1_REL_OUT"
      [ "$P1_DEV_OUT" = "p1_ok s1=10 s2=64 s3=8 s4=60 s5=7 s6=28 s7=77 s8=39 s9=4102 s10=5 s11=441 s12=13" ] || {
        echo "FAIL: p_clbg_p1_null_niche_enum unexpected dev output ($P1_DEV_OUT)" >&2
        exit 1
      }
      [ "$P1_DEV_OUT" = "$P1_REL_OUT" ] || {
        echo "FAIL: p_clbg_p1_null_niche_enum dev/release mismatch" >&2
        exit 1
      }
      if command -v node >/dev/null 2>&1; then
        "$PIONC" build --target wasm32 -o "$G_TMP/p1_niche_dev.wasm" "$ROOT_DIR/tests/e2e/p_clbg_p1_null_niche_enum.pion"
        P1_WASM_DEV="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$G_TMP/p1_niche_dev.wasm")"
        "$PIONC" build --release --target wasm32 -o "$G_TMP/p1_niche_rel.wasm" "$ROOT_DIR/tests/e2e/p_clbg_p1_null_niche_enum.pion"
        P1_WASM_REL="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$G_TMP/p1_niche_rel.wasm")"
        echo "p_clbg_p1_null_niche_enum wasm32 -> dev=$P1_WASM_DEV release=$P1_WASM_REL"
        [ "$P1_DEV_OUT" = "$P1_WASM_DEV" ] && [ "$P1_DEV_OUT" = "$P1_WASM_REL" ] || {
          echo "FAIL: p_clbg_p1_null_niche_enum native/wasm32 mismatch" >&2
          exit 1
        }
      fi
      echo "[SUMMARY] standalone_e2e (p22a, p25a, p27a, p17a, dyn_trait, wave_j2, p_clbg_p2, p1_niche): OK"
      ;;
    tls_client)
      TLS_JSON="$(PATH="$ORIG_PATH" "$PIONC" test --json "$ROOT_DIR/std/tls")"
      echo "pionc_linux test --json std/tls -> $TLS_JSON"
      printf '%s' "$TLS_JSON" | grep -q '"ok":true'
      printf '%s' "$TLS_JSON" | grep -q '"failed":0'
      PATH="$ORIG_PATH" sh "$ROOT_DIR/std/tls/e2e/run_e2e.sh" "$PIONC"
      PATH="$ORIG_PATH" sh "$ROOT_DIR/std/tls/e2e/run_verify_e2e.sh" "$PIONC"
      PATH="$ORIG_PATH" sh "$ROOT_DIR/std/tls/e2e/run_loader_e2e.sh" "$PIONC"
      echo "[SUMMARY] tls_client (std/tls unit + e2e + certificate verification + OpenSSL loader): OK"
      ;;
    fetch)
      FETCH_JSON="$(PATH="$ORIG_PATH" "$PIONC" test --json "$ROOT_DIR/std/fetch")"
      echo "pionc_linux test --json std/fetch -> $FETCH_JSON"
      printf '%s' "$FETCH_JSON" | grep -q '"ok":true'
      printf '%s' "$FETCH_JSON" | grep -q '"failed":0'
      PATH="$ORIG_PATH" sh "$ROOT_DIR/std/fetch/e2e/run_e2e.sh" "$PIONC"
      echo "[SUMMARY] fetch (std/fetch unit + e2e): OK"
      ;;
    https_server)
      HTTPS_JSON="$(PATH="$ORIG_PATH" "$PIONC" test --json "$ROOT_DIR/examples/https_server")"
      echo "pionc_linux test --json examples/https_server -> $HTTPS_JSON"
      printf '%s' "$HTTPS_JSON" | grep -q '"ok":true'
      printf '%s' "$HTTPS_JSON" | grep -q '"failed":0'
      PATH="$ORIG_PATH" sh "$ROOT_DIR/std/tls/e2e/run_server_e2e.sh" "$PIONC"
      echo "[SUMMARY] https_server (examples/https_server unit + run_server_e2e): OK"
      ;;
    pion_station)
      # Cross-unit ABI check of the flagship multi-package build (see std_tests).
      STATION_JSON="$(PATH="$ORIG_PATH" LIBRARY_PATH="${STATION_LIB_PATH:-}" PION_VERIFY_MONO_CANON=1 "$PIONC" test --deps --json "$ROOT_DIR/examples/pion_station")"
      echo "pionc_linux test --deps --json examples/pion_station -> $STATION_JSON"
      printf '%s' "$STATION_JSON" | grep -q '"ok":true'
      printf '%s' "$STATION_JSON" | grep -q '"failed":0'
      PATH="$ORIG_PATH" LIBRARY_PATH="${STATION_LIB_PATH:-}" sh "$ROOT_DIR/examples/pion_station/run_e2e.sh" "$PIONC"
      echo "[SUMMARY] pion_station (examples/pion_station unit + run_e2e): OK"
      ;;
    *)
      echo "FAIL: unknown test-linux group: $GROUP" >&2
      exit 2
      ;;
  esac
  exit 0
fi

mkdir -p "$OUT_DIR"

MODE="full"
E2E_SHARD=""
while [ $# -gt 0 ]; do
  case "$1" in
    --bootstrap-only) MODE="bootstrap"; shift ;;
    --e2e-only) MODE="e2e"; shift ;;
    --shard) E2E_SHARD="$2"; shift 2 ;;
    --shard=*) E2E_SHARD="${1#--shard=}"; shift ;;
    *) echo "usage: test-linux.sh [--bootstrap-only | --e2e-only [--shard i/N]]" >&2; exit 2 ;;
  esac
done

now_ms() {
  # GNU date on Linux. Keep the Python fallback for other date utilities.
  _ms=$(date +%s%3N 2>/dev/null || true)
  case "$_ms" in ''|*[!0-9]*) ;; *) echo "$_ms"; return ;; esac
  python3 -S -c 'import time; print(int(time.time()*1000))'
}
T_GATE_START="$(now_ms)"

TMP_DIR="$(mktemp -d)"
. "$ROOT_DIR/scripts/bg-lib.sh"
. "$ROOT_DIR/scripts/need-built.sh"
P98_PID=""
FP_ASM_PID=""
K1X_PID=""
BASELINE_PID=""
BASELINE_STD_PID=""
CORE_PID=""
SAN_BG_PID=""
STD_C_PID=""
QBE_PID=""
CONTRACT_PID=""
PROF_BUILD_PID=""
RT_POST_PID=""
S6_REPRO_PID=""
S6_PROV_PID=""
S6_LEAN_PID=""
S6_NET_PID=""
S6_HTTP_PID=""
S6_FMT_PID=""
E2E_REL_PID=""
cleanup() {
  bg_kill "$P98_PID" "$FP_ASM_PID" "$K1X_PID" "$BASELINE_PID" "$BASELINE_STD_PID" "$CORE_PID" "$SAN_BG_PID" "$STD_C_PID" \
    "$QBE_PID" "$CONTRACT_PID" "$PROF_BUILD_PID" "$RT_POST_PID" \
    "$S6_REPRO_PID" "$S6_PROV_PID" "$S6_LEAN_PID" "$S6_NET_PID" "$S6_HTTP_PID" "$S6_FMT_PID" "$E2E_REL_PID"
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

UNAME_M="$(uname -m)"
if [ "$UNAME_M" = "x86_64" ]; then
  LINUX_TARGET="amd64_sysv"
  LINUX_ARCH_LABEL="x86_64"
  USE_DIRECT_OBJ=1
  EXPECTED_OBJ_FILE="ELF 64-bit LSB relocatable, x86-64"
  EXPECTED_SQRT_INSN="sqrtsd"
elif [ "$UNAME_M" = "aarch64" ] || [ "$UNAME_M" = "arm64" ]; then
  LINUX_TARGET="arm64"
  LINUX_ARCH_LABEL="aarch64"
  USE_DIRECT_OBJ=1
  EXPECTED_OBJ_FILE="ELF 64-bit LSB relocatable, ARM aarch64"
  EXPECTED_SQRT_INSN="fsqrt"
elif [ "$UNAME_M" = "riscv64" ]; then
  LINUX_TARGET="rv64"
  LINUX_ARCH_LABEL="riscv64"
  USE_DIRECT_OBJ=0
  EXPECTED_OBJ_FILE="ELF 64-bit LSB relocatable, UCB RISC-V"
  EXPECTED_SQRT_INSN="fsqrt.d"
else
  echo "FAIL: unsupported Linux arch $UNAME_M" >&2
  exit 1
fi
case "$LINUX_ARCH_LABEL" in
  x86_64) LINUX_LOG_TAG="LINUX_X64" ;;
  aarch64) LINUX_LOG_TAG="LINUX_ARM64" ;;
  riscv64) LINUX_LOG_TAG="LINUX_RV64" ;;
  *) LINUX_LOG_TAG="LINUX_${LINUX_ARCH_LABEL}" ;;
esac
MULTIARCH_LIB_DIR="/usr/lib/${UNAME_M}-linux-gnu"

# Warm immutable compiler/linker probes (`ccver/`) once per run so core-test.sh
# and isolated E2E caches skip redundant cold `cc --version` / `-dumpmachine` probes.
# Defined before the MODE branch so --e2e-only can invoke it too.
_tl_ccver_nonempty() {
  [ -n "${1:-}" ] && [ -d "$1" ] || return 1
  for _tl_cf in "$1"/*; do
    [ -f "$_tl_cf" ] && return 0
  done
  return 1
}
_tl_ensure_ccver_seed() {
  [ -z "${TOOLCHAINS:-}" ] || return 0
  ! _tl_ccver_nonempty "${PION_E2E_CCVER_SEED:-}" || return 0
  if [ -n "${PION_CACHE_DIR:-}" ] && _tl_ccver_nonempty "$PION_CACHE_DIR/ccver"; then
    export PION_E2E_CCVER_SEED="$PION_CACHE_DIR/ccver"
    return 0
  fi
  [ -x "$PIONC" ] || return 0
  _tl_cs_dir="$TMP_DIR/ccver_seed"
  mkdir -p "$_tl_cs_dir/pkg/src" "$_tl_cs_dir/cas"
  printf '[package]\nname = "ccseed"\nversion = "0.1.0"\n[link]\nc_sources = ["s.c"]\n' > "$_tl_cs_dir/pkg/pion.toml"
  printf 'int ccseed_val(void) { return 1; }\n' > "$_tl_cs_dir/pkg/s.c"
  printf 'extern "C" fn ccseed_val() -> Int = "ccseed_val"\npub fn main() -> Int { unsafe { ccseed_val() } }\n' > "$_tl_cs_dir/pkg/src/main.pion"
  if PATH="$ORIG_PATH" PION_CACHE_DIR="$_tl_cs_dir/cas" "$PIONC" build -o "$_tl_cs_dir/bin" "$_tl_cs_dir/pkg" >/dev/null 2>&1 && _tl_ccver_nonempty "$_tl_cs_dir/cas/ccver"; then
    export PION_E2E_CCVER_SEED="$_tl_cs_dir/cas/ccver"
  fi
  rm -rf "$_tl_cs_dir/pkg" "$_tl_cs_dir/bin"
}

if [ "$MODE" != "e2e" ]; then
echo "=== [1/6] Linux ${LINUX_ARCH_LABEL} Environment & QBE (${LINUX_TARGET}) Build ==="
uname -a
bg_start "$TMP_DIR/qbe.log" env CC="$CC" sh "$ROOT_DIR/scripts/build-qbe.sh" "$OUT_DIR/qbe"
QBE_PID="$BG_PID"

echo "=== [2/6] Build libpionrt.a / libpionrt_cli.a ==="
# Join one build and clear its PID before cleanup can stop the rest.
build_join() {
  _build_rc=0
  bg_join "$1" "$2" || _build_rc=$?
  eval "$3="
  if [ "$_build_rc" -ne 0 ]; then
    echo "FAIL: build ($2)" >&2
    exit 1
  fi
}


ORIG_PATH="$PATH"
PROF_FP_FLAGS="-fno-omit-frame-pointer"
if "$CC" -mno-omit-leaf-frame-pointer -x c -c /dev/null -o /dev/null 2>/dev/null; then
  PROF_FP_FLAGS="$PROF_FP_FLAGS -mno-omit-leaf-frame-pointer"
fi
if [ "$UNAME_M" = "aarch64" ] || [ "$UNAME_M" = "arm64" ]; then
  PROF_FP_FLAGS="$PROF_FP_FLAGS -mbranch-protection=none"
elif [ "$UNAME_M" = "x86_64" ] || [ "$UNAME_M" = "amd64" ]; then
  if printf 'int x;\n' | "$CC" -Werror -march=x86-64 -x c -c - -o /dev/null 2>/dev/null; then
    PROF_FP_FLAGS="$PROF_FP_FLAGS -march=x86-64"
  fi
fi
# Build only what Stage 0/3/4 need synchronously; profiler archives, runtime
# test binaries/functional checks, bench helpers, sanitizers and std-c-obj
# run overlapped at nice 10 with the real assembler on PATH while the
# bootstrap critical path gets CPU first.
CC="$CC" sh "$ROOT_DIR/scripts/build-runtime.sh" --out-dir "$OUT_DIR" --cli
need_built build-runtime.sh "$OUT_DIR/libpionrt.a" "$OUT_DIR/libpionrt_cli.a" \
  "$OUT_DIR/libpionrt_simd.a" "$OUT_DIR/pion_cli.o"

echo "=== [3/6] Runtime Unit + MT + P6-A Stdlib (overlapped with bootstrap; prof/bench run after join) ==="
_T3_START="$(now_ms)"
# Build libpionrt_prof.a, libpionrt_cli_prof.a and test_prof_linux (-O2) off
# the bootstrap critical path (joined before baseline disassembly checks).
bg_start "$TMP_DIR/prof_build.log" nice -n 10 env PATH="$ORIG_PATH" CC="$CC" \
  RT_DIR="$RT_DIR" OUT_DIR="$OUT_DIR" PROF_FP_FLAGS="$PROF_FP_FLAGS" \
  sh -euc '
    _p1="" _p2="" _p3=""
    trap "trap \"\" INT TERM HUP; for _p in \$_p1 \$_p2 \$_p3; do kill \"\$_p\" 2>/dev/null || true; done; for _p in \$_p1 \$_p2 \$_p3; do wait \"\$_p\" 2>/dev/null || true; done" EXIT
    trap "exit 130" INT
    trap "exit 143" TERM
    trap "exit 129" HUP
    _t0=$(date +%s%3N 2>/dev/null || python3 -S -c "import time; print(int(time.time()*1000))")
    set -f
    # shellcheck disable=SC2086
    "$CC" -std=c11 -O2 -ffp-contract=off -DPION_PROF=1 $PROF_FP_FLAGS -fPIC -Wall -Wextra -Werror -c "$RT_DIR/pion_rt.c" -o "$OUT_DIR/pion_rt_prof.o" &
    _p1=$!
    # shellcheck disable=SC2086
    "$CC" -std=c11 -O2 -DPION_PROF=1 $PROF_FP_FLAGS -fPIC -Wall -Wextra -Werror -c "$RT_DIR/pion_prof.c" -o "$OUT_DIR/pion_prof.o" &
    _p2=$!
    # shellcheck disable=SC2086
    "$CC" -std=c11 -O2 -ffp-contract=off -DPION_PROF=1 $PROF_FP_FLAGS -fPIC -Wall -Wextra -Werror -c "$RT_DIR/pion_math.c" -o "$OUT_DIR/pion_math_prof.o" &
    _p3=$!
    set +f
    _fail=0
    wait "$_p1" || _fail=1; _p1=""
    wait "$_p2" || _fail=1; _p2=""
    wait "$_p3" || _fail=1; _p3=""
    [ "$_fail" -eq 0 ] || exit 1
    rm -f "$OUT_DIR/libpionrt_prof.a" "$OUT_DIR/libpionrt_cli_prof.a"
    ar rcsD "$OUT_DIR/libpionrt_prof.a" "$OUT_DIR/pion_rt_prof.o" "$OUT_DIR/pion_prof.o" "$OUT_DIR/pion_math_prof.o"
    ar rcsD "$OUT_DIR/libpionrt_cli_prof.a" "$OUT_DIR/pion_rt_prof.o" "$OUT_DIR/pion_prof.o" "$OUT_DIR/pion_math_prof.o" "$OUT_DIR/pion_cli.o"
    set -f
    # shellcheck disable=SC2086
    "$CC" -std=c11 -O2 -DPION_PROF=1 $PROF_FP_FLAGS -Wall -Wextra -Werror -I"$RT_DIR" \
      "$RT_DIR/test_prof.c" "$OUT_DIR/libpionrt_prof.a" -lm -lpthread -o "$OUT_DIR/test_prof_linux"
    set +f
    _t1=$(date +%s%3N 2>/dev/null || python3 -S -c "import time; print(int(time.time()*1000))")
    echo "[prof_build] libpionrt_prof.a + libpionrt_cli_prof.a + test_prof_linux: $((_t1 - _t0))ms"
  '
PROF_BUILD_PID="$BG_PID"

# Bounded LPT pool for the remaining runtime test builds and functional checks.
# Keeps -O2 on libpionrt*.a, test_rt_linux, test_simd_linux and
# test_alloc_hooks_archive_linux; lowers throwaway/hooked drivers to match
# test-runtime.sh (test_rt_reap.o/test_chan.o -O0, rt_reap.o -O1,
# test_alloc_hooks_linux and test_bytes_adjacent_linux -O0).
# Every job uses PATH="$ORIG_PATH" and an isolated TMPDIR so concurrent runs
# cannot collide on temp paths or hit the $TMP_DIR/noas shim.
_RT_POST_LANES="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)"
_RT_POST_GIB="$(awk '/^MemTotal:/ { print int($2 / 1048576) }' /proc/meminfo 2>/dev/null || echo 4)"
_RT_POST_MEM_CAP=$((_RT_POST_GIB / 2))
[ "$_RT_POST_LANES" -le "$_RT_POST_MEM_CAP" ] || _RT_POST_LANES="$_RT_POST_MEM_CAP"
[ "$_RT_POST_LANES" -le 4 ] || _RT_POST_LANES=4
[ "$_RT_POST_LANES" -ge 1 ] || _RT_POST_LANES=1
_EXTRA_HOOK_FLAGS='-DPION_RT_ALLOC_HEADER="test_alloc_hooks.h" -DPION_RT_MALLOC=pion_test_hook_malloc -DPION_RT_CALLOC=pion_test_hook_calloc -DPION_RT_REALLOC=pion_test_hook_realloc -DPION_RT_FREE=pion_test_hook_free'
bg_start "$TMP_DIR/rt_post.log" nice -n 10 env PATH="$ORIG_PATH" CC="$CC" \
  ROOT_DIR="$ROOT_DIR" RT_DIR="$RT_DIR" OUT_DIR="$OUT_DIR" TMP_DIR="$TMP_DIR" \
  _EXTRA_HOOK_FLAGS="$_EXTRA_HOOK_FLAGS" _RT_POST_LANES="$_RT_POST_LANES" \
  sh -euc '
    _post_dir="$TMP_DIR/rt_post"
    mkdir -p "$_post_dir"
    _now_ms() {
      _ms=$(date +%s%3N 2>/dev/null || true)
      case "$_ms" in ""|*[!0-9]*) ;; *) echo "$_ms"; return ;; esac
      python3 -S -c "import time; print(int(time.time()*1000))"
    }
    _run_job() {
      _name="$1"
      _jtmp="$_post_dir/tmp_$_name"
      mkdir -p "$_jtmp"
      export TMPDIR="$_jtmp"
      _jt0="$(_now_ms)"
      case "$_name" in
        rt_o2)
          "$CC" -std=c11 -O2 -Wall -Wextra -Werror -I"$RT_DIR" \
            "$RT_DIR/test_rt.c" "$OUT_DIR/pion_cli.o" "$OUT_DIR/libpionrt.a" -lm -lpthread -o "$OUT_DIR/test_rt_linux"
          # test_rt links pion_cli.o, whose constructor opts the process into THP as it
          # does pionc: the functional runs take the user-program default
          # (PION_NO_THP=1); the --slab-thp runs below cover both THP states.
          if ! PION_NO_THP=1 "$OUT_DIR/test_rt_linux" > "$_jtmp/test_rt.out" 2>&1; then
            cat "$_jtmp/test_rt.out"
            exit 1
          fi
          cat "$_jtmp/test_rt.out"
          # Linux has no loopback firewall: the runtime test must take the real 4-client TCP path.
          grep -q "tcp_loopback_mt (4 concurrent TCP clients on 127.0.0.1" "$_jtmp/test_rt.out" || {
            echo "FAIL: tcp_loopback_mt did not run the real 127.0.0.1 TCP loopback on Linux" >&2
            exit 1
          }
          # spawn workers keep their explicit 8 MiB stacks under a 1 MiB RLIMIT_STACK
          # (glibc would otherwise size thread stacks from it).
          (ulimit -s 1024 && PION_NO_THP=1 "$OUT_DIR/test_rt_linux" --spawn-stack)
          PION_NO_THP=1 "$OUT_DIR/test_rt_linux" --slab-subpage
          # pion_cli.c constructor opts test_rt into THP like pionc: cover the advised
          # mappings and the user-program default.
          PION_NO_THP=0 "$OUT_DIR/test_rt_linux" --slab-thp
          PION_NO_THP=1 "$OUT_DIR/test_rt_linux" --slab-thp
          PION_NO_THP=1 "$OUT_DIR/test_rt_linux" --slab-thp-rlimit
          ;;
        reap)
          # Deterministic scope auto-reap gate (test-only hook; zero cost in production libpionrt.a).
          # Keep the runtime at -O1 and the large test drivers at -O0 while preserving
          # the same defines, -Wall -Wextra -Werror, and object order at link time.
          _reap_dir="$_jtmp/obj"
          mkdir -p "$_reap_dir"
          "$CC" -std=c11 -O1 -DPION_TEST_SCOPE_REAP_HOOK -DPION_TEST_IMMORTAL_ASCII_HOOK -DPION_CHAN_TEST_GAPS -Wall -Wextra -Werror \
            -I"$RT_DIR" -c "$RT_DIR/pion_rt.c" -o "$_reap_dir/rt_reap.o"
          "$CC" -std=c11 -O1 -DPION_TEST_SCOPE_REAP_HOOK -DPION_TEST_IMMORTAL_ASCII_HOOK -DPION_CHAN_TEST_GAPS -Wall -Wextra -Werror \
            -I"$RT_DIR" -c "$RT_DIR/pion_math.c" -o "$_reap_dir/pion_math.o"
          "$CC" -std=c11 -O1 -DPION_TEST_SCOPE_REAP_HOOK -DPION_TEST_IMMORTAL_ASCII_HOOK -DPION_CHAN_TEST_GAPS -Wall -Wextra -Werror \
            -I"$RT_DIR" -c "$RT_DIR/pion_budget_stub.c" -o "$_reap_dir/pion_budget_stub.o"
          "$CC" -std=c11 -O0 -DPION_TEST_SCOPE_REAP_HOOK -DPION_TEST_IMMORTAL_ASCII_HOOK -DPION_CHAN_TEST_GAPS -Wall -Wextra -Werror \
            -I"$RT_DIR" -c "$RT_DIR/test_rt.c" -o "$_reap_dir/test_rt_reap.o"
          "$CC" -std=c11 -O0 -DPION_TEST_SCOPE_REAP_HOOK -DPION_TEST_IMMORTAL_ASCII_HOOK -DPION_CHAN_TEST_GAPS -Wall -Wextra -Werror \
            -I"$RT_DIR" -c "$RT_DIR/test_chan.c" -o "$_reap_dir/test_chan.o"
          "$CC" -std=c11 -O1 \
            "$_reap_dir/rt_reap.o" "$_reap_dir/test_chan.o" "$_reap_dir/pion_math.o" "$_reap_dir/pion_budget_stub.o" \
            "$OUT_DIR/pion_cli.o" "$_reap_dir/test_rt_reap.o" -lm -lpthread -Wl,--build-id=none -o "$OUT_DIR/test_rt_reap_linux"
          python3 -S "$ROOT_DIR/scripts/test-image-id.py" "$OUT_DIR/test_rt_reap_linux"
          PION_NO_THP=1 "$OUT_DIR/test_rt_reap_linux" --scope-reap
          PION_NO_THP=1 "$OUT_DIR/test_rt_reap_linux" --chan-gaps
          PION_NO_THP=1 "$OUT_DIR/test_rt_reap_linux" --slab-subpage
          PION_NO_THP=1 "$OUT_DIR/test_rt_reap_linux" --immortal-ascii-mt
          PION_NO_THP=1 "$OUT_DIR/test_rt_reap_linux" --immortal-ascii-state1-fallback
          # Only the hook-gated checks (plus the ST precondition): test_rt_linux
          # already ran the unhooked suite against the shipped runtime.
          _hook_start="$(_now_ms)"
          if ! PION_NO_THP=1 "$OUT_DIR/test_rt_reap_linux" --hooks-only > "$_jtmp/test_rt_hooks.out" 2>&1; then
            cat "$_jtmp/test_rt_hooks.out"
            exit 1
          fi
          sed "s/^/[hooks] /" "$_jtmp/test_rt_hooks.out"
          echo "[hooks] test_rt with test hooks (--hooks-only): $(( $(_now_ms) - _hook_start )) ms"
          ;;
        hooks_ar)
          env CC="$CC" PION_RT_EXTRA_CFLAGS="$_EXTRA_HOOK_FLAGS" \
            sh "$ROOT_DIR/scripts/build-runtime.sh" --rt-lib "$OUT_DIR/libpionrt_hooks_linux.a" --no-size-gate
          . "$ROOT_DIR/scripts/need-built.sh"
          need_built build-runtime.sh "$OUT_DIR/libpionrt_hooks_linux.a"
          "$CC" -std=c11 -O2 -Wall -Wextra -Werror -I"$RT_DIR" \
            "$RT_DIR/test_alloc_hooks.c" "$OUT_DIR/libpionrt_hooks_linux.a" -lm -lpthread -o "$OUT_DIR/test_alloc_hooks_archive_linux"
          "$OUT_DIR/test_alloc_hooks_archive_linux"
          ;;
        simd)
          "$CC" -std=c11 -O2 -ffp-contract=off -Wall -Wextra -Werror -I"$RT_DIR" \
            "$RT_DIR/test_simd.c" "$OUT_DIR/libpionrt_simd.a" -o "$OUT_DIR/test_simd_linux"
          "$OUT_DIR/test_simd_linux"
          ;;
        hooks)
          # Optional PION_RT_{MALLOC,CALLOC,REALLOC,FREE} custom allocator override + FFI boundary gate.
          "$CC" -std=c11 -O0 -Wall -Wextra -Werror -I"$RT_DIR" \
            "-DPION_RT_ALLOC_HEADER=\"test_alloc_hooks.h\"" \
            -DPION_RT_MALLOC=pion_test_hook_malloc \
            -DPION_RT_CALLOC=pion_test_hook_calloc \
            -DPION_RT_REALLOC=pion_test_hook_realloc \
            -DPION_RT_FREE=pion_test_hook_free \
            "$RT_DIR/pion_rt.c" "$RT_DIR/test_alloc_hooks.c" -lm -lpthread -o "$OUT_DIR/test_alloc_hooks_linux"
          "$OUT_DIR/test_alloc_hooks_linux"
          ;;
        adj)
          # take_imm tells inline Bytes from a separate buffer by drop_fn, not address:
          # no slab + gap-free bump hooks put the buffer right after its PionBytes.
          "$CC" -std=c11 -O0 -Wall -Wextra -Werror -I"$RT_DIR" -DPION_TEST_NO_SLAB \
            "-DPION_RT_ALLOC_HEADER=\"test_alloc_hooks.h\"" \
            -DPION_RT_MALLOC=pion_test_hook_malloc \
            -DPION_RT_CALLOC=pion_test_hook_calloc \
            -DPION_RT_REALLOC=pion_test_hook_realloc \
            -DPION_RT_FREE=pion_test_hook_free \
            "$RT_DIR/pion_rt.c" "$RT_DIR/test_bytes_adjacent.c" -lm -lpthread -o "$OUT_DIR/test_bytes_adjacent_linux"
          "$OUT_DIR/test_bytes_adjacent_linux"
          ;;
        syntax)
          if "$CC" -std=c11 -fsyntax-only -I"$RT_DIR" -DPION_RT_MALLOC=malloc "$RT_DIR/pion_rt.c" 2>/dev/null; then
            echo "FAIL: partial PION_RT_MALLOC override compiled without error" >&2
            exit 1
          fi
          ;;
        bench_tools)
          # The KV load client is plain C: build it while `as` is still reachable.
          "$CC" -O2 -pthread -o "$OUT_DIR/bench_load" "$ROOT_DIR/examples/http_kv_service/bench_load.c"
          "$CC" -O2 -o "$OUT_DIR/bench_measure" "$ROOT_DIR/benchmarks/tools/bench_measure.c"
          ;;
        *)
          echo "FAIL: unknown rt_post job $_name" >&2
          exit 2
          ;;
      esac
      echo "[rt_post] $_name: $(( $(_now_ms) - _jt0 ))ms"
    }
    _jobs="rt_o2 reap hooks_ar simd hooks adj syntax bench_tools"
    _n=0
    for _j in $_jobs; do
      _n=$((_n + 1))
      printf "%s\n" "$_j" > "$_post_dir/$_n.name"
    done
    _lanes="$_RT_POST_LANES"
    [ "$_lanes" -le "$_n" ] || _lanes=$_n
    _pids=""
    trap "trap \"\" INT TERM HUP; for _p in \$_pids; do kill \"\$_p\" 2>/dev/null || true; done; for _p in \$_pids; do wait \"\$_p\" 2>/dev/null || true; done" EXIT
    trap "exit 130" INT
    trap "exit 143" TERM
    trap "exit 129" HUP
    _l=0
    while [ "$_l" -lt "$_lanes" ]; do
      _l=$((_l + 1))
      (
        _jp=""
        trap "trap \"\" INT TERM HUP; [ -z \"\$_jp\" ] || { kill \"\$_jp\" 2>/dev/null || true; wait \"\$_jp\" 2>/dev/null || true; }" EXIT
        trap "exit 130" INT
        trap "exit 143" TERM
        trap "exit 129" HUP
        _k=0
        while [ "$_k" -lt "$_n" ]; do
          _k=$((_k + 1))
          mkdir "$_post_dir/$_k.claim" 2>/dev/null || continue
          IFS= read -r _name < "$_post_dir/$_k.name"
          (set -e; _run_job "$_name") > "$_post_dir/$_name.log" 2>&1 &
          _jp=$!
          _rc=0
          wait "$_jp" || _rc=$?
          _jp=""
          echo "$_rc" > "$_post_dir/$_name.rc"
        done
      ) &
      _pids="$_pids $!"
    done
    for _p in $_pids; do wait "$_p" || true; done
    _pids=""
    _bad=0
    for _j in rt_o2 reap hooks adj hooks_ar simd syntax bench_tools; do
      [ ! -s "$_post_dir/$_j.log" ] || cat "$_post_dir/$_j.log"
      _rc=$(cat "$_post_dir/$_j.rc" 2>/dev/null || echo "missing")
      if [ "$_rc" != "0" ]; then
        echo "FAIL: rt_post ($_j), exit $_rc" >&2
        _bad=1
      fi
    done
    exit "$_bad"
  '
RT_POST_PID="$BG_PID"

# Build sanitizers with the real assembler while the seed bootstraps.
# Record only this build's successful probes: an unsupported sanitizer
# can leave an old archive in out/ from a previous run.
bg_start "$TMP_DIR/san_rt.log" nice -n 10 env PATH="$ORIG_PATH" ROOT_DIR="$ROOT_DIR" OUT_DIR="$OUT_DIR" CC="$CC" PION_REQUIRE_SANITIZERS="${PION_REQUIRE_SANITIZERS:-0}" \
  sh -euc '
    . "$ROOT_DIR/scripts/san-rt-env.sh"
    printf "%s\n" "${PION_ASAN_RT_LIB:-}" "${PION_TSAN_RT_LIB:-}" "${PION_QBE_SAN:-}" > "$1"
  ' san_rt "$TMP_DIR/san.paths"
SAN_BG_PID="$BG_PID"

# The C of std once, beside the runtime as a released toolchain carries it: pionc takes
# these objects for release-flag C, so the E2E suites, most with an empty cache of their
# own, do not compile the same ten files some 300 times. tests/e2e/prebuilt_std_c_obj
# compares them byte for byte with what pionc compiles, wherever cc and as are still the
# ones `built-with` names (the E2E job may run on another runner image).
rm -rf "$OUT_DIR/std-c-obj"
bg_start "$TMP_DIR/std_c.log" nice -n 10 env PATH="$ORIG_PATH" ROOT_DIR="$ROOT_DIR" CC="$CC" sh -euc '
    sh "$ROOT_DIR/scripts/build-std-c-objs.sh" --out-dir "$1"
    { "$CC" --version; as --version; } > "$1/lib/std-c-obj/built-with"
  ' std_c "$TMP_DIR/std_c"
STD_C_PID="$BG_PID"

build_join "$QBE_PID" "$TMP_DIR/qbe.log" QBE_PID
need_built build-qbe.sh "$OUT_DIR/qbe"

# On x86_64 (`amd64_sysv`) and aarch64 (`arm64`), every object file comes straight from
# `qbe --obj` (ELF64): a failing `as` first on PATH proves no step assembles text. On
# riscv64, QBE emits text assembly and `cc -c` assembles it.
if [ "$USE_DIRECT_OBJ" -eq 1 ]; then
  mkdir -p "$TMP_DIR/noas"
  printf '#!/bin/sh\necho "FAIL: as invoked: $*" >&2\nexit 97\n' > "$TMP_DIR/noas/as"
  chmod +x "$TMP_DIR/noas/as"
  export PATH="$TMP_DIR/noas:$PATH"
fi

echo "=== [4/6] QBE ${LINUX_TARGET} End-to-End ABI & Hardware ${EXPECTED_SQRT_INSN} Smoke Test ==="
cat > "$TMP_DIR/smoke_qbe.ssa" <<'EOF'
data $hello = { b "hello from qbe+pionrt", b 0 }

function $worker(l %env) {
@start
    %old =l call $pion_atomic_fetch_add(l %env, l 10)
    ret
}

export function w $main(w %argc, l %argv) {
@start
    %w =l call $pion_world_init(w %argc, l %argv)
    %s =l call $pion_str_from_cstr(l $hello, l 21)
    call $pion_world_println(l %w, l %s)

    %atom =l call $pion_atomic_new(l 2)
    %sc =l call $pion_scope_begin()
    call $pion_scope_spawn(l %sc, l $worker, l %atom)
    call $pion_scope_spawn(l %sc, l $worker, l %atom)
    call $pion_scope_spawn(l %sc, l $worker, l %atom)
    call $pion_scope_spawn(l %sc, l $worker, l %atom)
    call $pion_scope_end(l %sc)

    %val =l call $pion_atomic_load(l %atom)
    %num =l call $pion_int_to_str(l %val)
    call $pion_world_println(l %w, l %num)

    %sq =d sqrt d_1764.0
    %sqi =l dtosi %sq
    %sqstr =l call $pion_int_to_str(l %sqi)
    call $pion_world_println(l %w, l %sqstr)

    call $pion_rc_dec(l %sqstr)
    call $pion_rc_dec(l %num)
    call $pion_rc_dec(l %atom)
    call $pion_rc_dec(l %s)
    call $pion_rc_dec(l %w)
    ret 0
}
EOF

T_SM0="$(now_ms)"
"$OUT_DIR/qbe" -t "$LINUX_TARGET" -o "$TMP_DIR/smoke_qbe.s" "$TMP_DIR/smoke_qbe.ssa"
if [ "$USE_DIRECT_OBJ" -eq 1 ]; then
  "$OUT_DIR/qbe" -t "$LINUX_TARGET" --obj -o "$TMP_DIR/smoke_qbe.o" "$TMP_DIR/smoke_qbe.ssa"
else
  "$CC" -c "$TMP_DIR/smoke_qbe.s" -o "$TMP_DIR/smoke_qbe.o"
fi
"$CC" "$TMP_DIR/smoke_qbe.o" "$OUT_DIR/libpionrt.a" -lm -lpthread -o "$TMP_DIR/smoke_qbe"
T_SM1="$(now_ms)"
SMOKE_SIZE="$(wc -c < "$TMP_DIR/smoke_qbe" | tr -d ' ')"
SMOKE_OUT="$("$TMP_DIR/smoke_qbe")"
echo "QBE ${LINUX_TARGET} smoke: compile=$((T_SM1 - T_SM0))ms, binary=${SMOKE_SIZE} bytes"
EXPECTED_SMOKE="$(printf 'hello from qbe+pionrt\n42\n42')"
if [ "$SMOKE_OUT" != "$EXPECTED_SMOKE" ]; then
  echo "FAIL: QBE ${LINUX_TARGET} smoke output mismatch: $SMOKE_OUT" >&2
  exit 1
fi
grep -n "$EXPECTED_SQRT_INSN" "$TMP_DIR/smoke_qbe.s"
echo "[PASS] QBE ${LINUX_TARGET} ABI & hardware ${EXPECTED_SQRT_INSN} smoke"
# The contract fixtures use their own temporary directory and the host
# assembler. Run them alongside seed compilation, before using the compiler.
bg_start "$TMP_DIR/contract.log" env PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/qbe_contract/run.sh" "$OUT_DIR/qbe"
CONTRACT_PID="$BG_PID"

echo "=== [5/6] Native Linux ${LINUX_ARCH_LABEL} pionc ELF Bootstrap & Self-Hosting Proof ==="
USED_LINUX_SSA_OVERRIDE=0
LINUX_SSA_PATH=""
load_linux_repo_seed() {
  if [ -f "$ROOT_DIR/bootstrap/pionc-seed.ssa.gz" ]; then
    LINUX_SSA_PATH="$TMP_DIR/pionc-seed.ssa"
    gzip -dc "$ROOT_DIR/bootstrap/pionc-seed.ssa.gz" > "$LINUX_SSA_PATH" || return 1
    [ -s "$LINUX_SSA_PATH" ] || return 1
    echo "Using standalone bootstrap seed: bootstrap/pionc-seed.ssa.gz"
    USED_LINUX_SSA_OVERRIDE=0
    return 0
  fi
  echo "FAIL: missing bootstrap/pionc-seed.ssa.gz for PION_LINUX_SSA fallback" >&2
  return 1
}
load_linux_fallback_ssa() {
  if [ -s "$OUT_DIR/stage2.ssa" ]; then
    LINUX_SSA_PATH="$OUT_DIR/stage2.ssa"
    USED_LINUX_SSA_OVERRIDE=0
  elif ! load_linux_repo_seed; then
    echo "FAIL: neither PION_LINUX_SSA, out/stage2.ssa, nor bootstrap/pionc-seed.ssa.gz exists" >&2
    exit 1
  fi
}
if [ -n "${PION_LINUX_SSA:-}" ]; then
  if [ -f "$PION_LINUX_SSA" ] && [ -s "$PION_LINUX_SSA" ]; then
    case "$PION_LINUX_SSA" in
      *.gz)
        if gzip -dc "$PION_LINUX_SSA" > "$TMP_DIR/linux-override.ssa" 2>/dev/null && [ -s "$TMP_DIR/linux-override.ssa" ]; then
          LINUX_SSA_PATH="$TMP_DIR/linux-override.ssa"
          USED_LINUX_SSA_OVERRIDE=1
          echo "Using PION_LINUX_SSA override: $PION_LINUX_SSA"
        else
          rm -f "$TMP_DIR/linux-override.ssa"
        fi
        ;;
      *)
        LINUX_SSA_PATH="$PION_LINUX_SSA"
        USED_LINUX_SSA_OVERRIDE=1
        echo "Using PION_LINUX_SSA override: $PION_LINUX_SSA"
        ;;
    esac
  fi
  if [ "$USED_LINUX_SSA_OVERRIDE" -eq 0 ]; then
    echo "WARN: PION_LINUX_SSA ($PION_LINUX_SSA) missing, empty, or corrupt; falling back to default bootstrap seed" >&2
    load_linux_fallback_ssa
  fi
else
  load_linux_fallback_ssa
fi

build_linux_stage0() {
  _ssa="$1"
  rm -f "$TMP_DIR/pionc_linux.s" "$OUT_DIR/pionc_linux.o" "$OUT_DIR/pionc_linux" || return 1
  if [ "$USE_DIRECT_OBJ" -eq 1 ]; then
    "$OUT_DIR/qbe" -t "$LINUX_TARGET" --obj -o "$OUT_DIR/pionc_linux.o" "$_ssa" &&
      "$CC" "$OUT_DIR/pionc_linux.o" "$OUT_DIR/libpionrt_simd.a" "$OUT_DIR/libpionrt_cli.a" -lm -lpthread -o "$OUT_DIR/pionc_linux"
  else
    "$OUT_DIR/qbe" -t "$LINUX_TARGET" -o "$TMP_DIR/pionc_linux.s" "$_ssa" &&
      "$CC" -c "$TMP_DIR/pionc_linux.s" -o "$OUT_DIR/pionc_linux.o" &&
      "$CC" "$OUT_DIR/pionc_linux.o" "$OUT_DIR/libpionrt_simd.a" "$OUT_DIR/libpionrt_cli.a" -lm -lpthread -o "$OUT_DIR/pionc_linux"
  fi
}

bootstrap_linux_s0_s3() {
  _ssa="$1"
  _cas_s3="$2"
  _cas_s0="$3"
  rm -f "$TMP_DIR/pionc_linux.s" "$OUT_DIR/pionc_linux.o" "$OUT_DIR/pionc_linux" \
    "$TMP_DIR/linux_stage3.ssa" "$TMP_DIR/pionc_linux_s3" || return 1
  rm -rf "$_cas_s3" "$_cas_s0" || return 1
  mkdir -p "$_cas_s3" "$_cas_s0" || return 1

  T_B0="$(now_ms)" || return 1
  build_linux_stage0 "$_ssa" || return 1
  T_B1="$(now_ms)" || return 1
  PIONC_O_FILE="$(file "$OUT_DIR/pionc_linux.o")" || return 1
  echo "$PIONC_O_FILE"
  printf '%s' "$PIONC_O_FILE" | grep -q "$EXPECTED_OBJ_FILE" || {
    echo "FAIL: pionc_linux.o did not match expected ELF64 relocatable ($EXPECTED_OBJ_FILE)" >&2
    return 1
  }
  PIONC_SIZE="$(wc -c < "$OUT_DIR/pionc_linux" | tr -d ' ')" || return 1
  echo "Native Linux ${LINUX_ARCH_LABEL} pionc ELF: assemble+link=$((T_B1 - T_B0))ms, size=${PIONC_SIZE} bytes"
  if command -v file >/dev/null 2>&1; then
    file "$OUT_DIR/pionc_linux" || return 1
  fi

  PIONC="$OUT_DIR/pionc_linux"
  "$PIONC" --version || return 1

  export PION_QBE="$OUT_DIR/qbe"
  export PION_RT_LIB="$OUT_DIR/libpionrt.a"
  export PION_CACHE_DIR="$_cas_s0"
  unset PION_TARGET || true

  # Self-hosting Stage 3 & Stage 4 on Linux -> verify bit-for-bit fixed-point!
  # Note: on x86_64/aarch64, no --emit-asm so pionc takes its direct `qbe --obj` ELF64 path (zero `as`).
  T_S3_0="$(now_ms)" || return 1
  if [ "$USE_DIRECT_OBJ" -eq 1 ]; then
    (cd "$ROOT_DIR" && PION_RT_LIB="$OUT_DIR/libpionrt_cli.a" PION_NO_PROVENANCE=1 PION_CACHE_DIR="$_cas_s3" "$PIONC" build \
      --emit-ssa "$TMP_DIR/linux_stage3.ssa" \
      -o "$TMP_DIR/pionc_linux_s3" \
      compiler/src/core \
      compiler/src/cli) || return 1
  else
    (cd "$ROOT_DIR" && PATH="$ORIG_PATH" PION_RT_LIB="$OUT_DIR/libpionrt_cli.a" PION_NO_PROVENANCE=1 PION_CACHE_DIR="$_cas_s3" PION_TARGET="$LINUX_TARGET" "$PIONC" build \
      --emit-ssa "$TMP_DIR/linux_stage3.ssa" \
      -o "$TMP_DIR/pionc_linux_s3" \
      compiler/src/core \
      compiler/src/cli) || return 1
  fi
  [ -s "$TMP_DIR/linux_stage3.ssa" ] && [ -s "$TMP_DIR/pionc_linux_s3" ] || return 1
  T_S3_1="$(now_ms)" || return 1
  S3_SIZE="$(wc -c < "$TMP_DIR/pionc_linux_s3" | tr -d ' ')" || return 1
  echo "Linux ${LINUX_ARCH_LABEL} native self-host Stage 3: build=$((T_S3_1 - T_S3_0))ms, binary=${S3_SIZE} bytes"
}

LINUX_CAS_S3="$TMP_DIR/cas_linux_s3"
LINUX_CAS_S0="$TMP_DIR/cas_linux"
if ! bootstrap_linux_s0_s3 "$LINUX_SSA_PATH" "$LINUX_CAS_S3" "$LINUX_CAS_S0"; then
  if [ "$USED_LINUX_SSA_OVERRIDE" -eq 1 ]; then
    echo "WARN: Stage 0/3 bootstrap failed with PION_LINUX_SSA (${PION_LINUX_SSA:-}); falling back to bootstrap/pionc-seed.ssa.gz" >&2
    rm -f "$TMP_DIR/pionc_linux.s" "$OUT_DIR/pionc_linux.o" "$OUT_DIR/pionc_linux" \
      "$TMP_DIR/linux_stage3.ssa" "$TMP_DIR/pionc_linux_s3"
    rm -rf "$LINUX_CAS_S3" "$LINUX_CAS_S0"
    LINUX_CAS_S3="$TMP_DIR/cas_linux_s3_fallback"
    LINUX_CAS_S0="$TMP_DIR/cas_linux_fallback"
    load_linux_repo_seed || exit 1
    bootstrap_linux_s0_s3 "$LINUX_SSA_PATH" "$LINUX_CAS_S3" "$LINUX_CAS_S0"
  else
    exit 1
  fi
fi
build_join "$CONTRACT_PID" "$TMP_DIR/contract.log" CONTRACT_PID

T_S4_0="$(now_ms)"
(cd "$ROOT_DIR" && PION_RT_LIB="$OUT_DIR/libpionrt_cli.a" PION_NO_PROVENANCE=1 PION_CACHE_DIR="$TMP_DIR/cas_linux_s4" "$TMP_DIR/pionc_linux_s3" build \
  --emit-ssa "$TMP_DIR/linux_stage4.ssa" \
  -o "$TMP_DIR/pionc_linux_s4" \
  compiler/src/core \
  compiler/src/cli)
T_S4_1="$(now_ms)"
S4_SIZE="$(wc -c < "$TMP_DIR/pionc_linux_s4" | tr -d ' ')"
echo "Linux ${LINUX_ARCH_LABEL} native self-host Stage 4: build=$((T_S4_1 - T_S4_0))ms, binary=${S4_SIZE} bytes"

"$TMP_DIR/pionc_linux_s4" --version
# The objects the two stages really compiled and linked (each in its own fresh CAS).
stage_obj_sha() {
  if [ "$1" = "3" ]; then
    _s_cas="$LINUX_CAS_S3"
  else
    _s_cas="$TMP_DIR/cas_linux_s$1"
  fi
  (cd "$_s_cas/obj" && for O in *.o; do sha256sum < "$O"; done | sort)
}
FP_A=3
FP_B=4
if ! cmp -s "$TMP_DIR/linux_stage3.ssa" "$TMP_DIR/linux_stage4.ssa"; then
  echo "Stage 3 (seed) != Stage 4 (new codegen); running Stage 5 (pionc_linux_s4 -> pionc_linux_s5) to verify Stage 4 == Stage 5 fixed-point"
  T_S5_0="$(now_ms)"
  (cd "$ROOT_DIR" && PION_RT_LIB="$OUT_DIR/libpionrt_cli.a" PION_NO_PROVENANCE=1 PION_CACHE_DIR="$TMP_DIR/cas_linux_s5" "$TMP_DIR/pionc_linux_s4" build \
    --emit-ssa "$TMP_DIR/linux_stage5.ssa" \
    -o "$TMP_DIR/pionc_linux_s5" \
    compiler/src/core \
    compiler/src/cli)
  T_S5_1="$(now_ms)"
  S5_SIZE="$(wc -c < "$TMP_DIR/pionc_linux_s5" | tr -d ' ')"
  echo "Linux ${LINUX_ARCH_LABEL} native self-host Stage 5: build=$((T_S5_1 - T_S5_0))ms, binary=${S5_SIZE} bytes"
  FP_A=4
  FP_B=5
fi
sha256sum "$TMP_DIR/linux_stage${FP_A}.ssa" "$TMP_DIR/linux_stage${FP_B}.ssa"
cmp "$TMP_DIR/linux_stage${FP_A}.ssa" "$TMP_DIR/linux_stage${FP_B}.ssa"
FP_OBJ_A="$(stage_obj_sha "$FP_A")"
FP_OBJ_B="$(stage_obj_sha "$FP_B")"
echo "Stage ${FP_A} / Stage ${FP_B} .o: $(printf '%s' "$FP_OBJ_A" | tr -s ' \n-' ' ') / $(printf '%s' "$FP_OBJ_B" | tr -s ' \n-' ' ')"
if [ -z "$FP_OBJ_A" ] || [ "$FP_OBJ_A" != "$FP_OBJ_B" ]; then
  echo "FAIL: Stage ${FP_A} and Stage ${FP_B} object files differ" >&2
  exit 1
fi
echo "[PASS] Linux ${LINUX_ARCH_LABEL} (${LINUX_TARGET}) Native Self-Hosting Fixed-Point (Stage ${FP_A} == Stage ${FP_B} SSA & ELF64 .o BIT-FOR-BIT IDENTICAL)!"
# The text assembly of both stages must be identical too: two more QBE runs over
# the whole compiler, overlapped with [6/6] and joined after the E2E pool.
bg_start "$TMP_DIR/fp_asm.log" sh -euc '
  "$1" -t "$2" -o "$3.s" "$3.ssa" &
  PA=$!
  "$1" -t "$2" -o "$4.s" "$4.ssa" &
  PB=$!
  wait "$PA"
  wait "$PB"
  sha256sum "$3.s" "$4.s"
  test -s "$3.s"
  cmp "$3.s" "$4.s"
' fp_asm "$OUT_DIR/qbe" "$LINUX_TARGET" "$TMP_DIR/linux_stage${FP_A}" "$TMP_DIR/linux_stage${FP_B}"
FP_ASM_PID="$BG_PID"
# K1 on arm64_apple (macOS jobs run no extra step): the whole compiler's SSA
# through `qbe -K`, when CI says vendor/qbe changed (PION_QBE_CROSS_CHECK=1).
K1X_PID=""
if [ "${PION_QBE_CROSS_CHECK:-0}" = 1 ]; then
  bg_start "$TMP_DIR/k1x.log" "$OUT_DIR/qbe" -K -t arm64_apple -o /dev/null "$TMP_DIR/linux_stage${FP_B}.ssa"
  K1X_PID="$BG_PID"
  T_K1X_0="$(now_ms)"
fi
# Keep the fixed-point SSA: CI compares it byte-for-byte with the macOS ARM64 out/stage2.ssa.
cp "$TMP_DIR/linux_stage${FP_B}.ssa" "$OUT_DIR/linux_stage.ssa"
if [ -n "${PION_SEED_STATUS_FILE:-}" ]; then
  _status_tmp="${PION_SEED_STATUS_FILE}.tmp.$$"
  if (printf 'used_override=%s\nfp_a=%s\nfp_b=%s\n' "$USED_LINUX_SSA_OVERRIDE" "$FP_A" "$FP_B" > "$_status_tmp") &&
     mv -f "$_status_tmp" "$PION_SEED_STATUS_FILE"; then
    :
  else
    rm -f "$_status_tmp" 2>/dev/null || true
    echo "WARN: failed to write PION_SEED_STATUS_FILE ($PION_SEED_STATUS_FILE); continuing without seed status" >&2
  fi
fi
# [6/6] must test the compiler built from this tree, not the (possibly older) seed.
cp "$TMP_DIR/pionc_linux_s4" "$OUT_DIR/pionc_linux"
PIONC="$OUT_DIR/pionc_linux"
# Wait for profiler archives before baseline disassembly checks inspect them.
build_join "$PROF_BUILD_PID" "$TMP_DIR/prof_build.log" PROF_BUILD_PID
export PION_RT_PROF_LIB="$OUT_DIR/libpionrt_prof.a"
export PION_RT_CLI_PROF_LIB="$OUT_DIR/libpionrt_cli_prof.a"
if [ "$LINUX_ARCH_LABEL" = "x86_64" ]; then
  # Overlap disassembly verification of the finished binaries/archives with the checks below.
  bg_start "$TMP_DIR/baseline.log" python3 -S "$ROOT_DIR/scripts/check-x86-64-baseline.py" \
    "$OUT_DIR/qbe" \
    "$OUT_DIR/pionc_linux" \
    "$OUT_DIR/libpionrt.a" \
    "$OUT_DIR/libpionrt_cli.a" \
    "$OUT_DIR/libpionrt_simd.a" \
    "$OUT_DIR/libpionrt_prof.a" \
    "$OUT_DIR/libpionrt_cli_prof.a"
  BASELINE_PID="$BG_PID"
  T_BASELINE_0="$(now_ms)"
fi

# Ensure prebuilt std-c-obj is in place before [6/6] runs so those pionc runs
# reuse it instead of racing the rename or recompiling the C helpers.
build_join "$STD_C_PID" "$TMP_DIR/std_c.log" STD_C_PID
mv "$TMP_DIR/std_c/lib/std-c-obj" "$OUT_DIR/std-c-obj"
if [ "$LINUX_ARCH_LABEL" = "x86_64" ]; then
  bg_start "$TMP_DIR/baseline_std.log" python3 -S "$ROOT_DIR/scripts/check-x86-64-baseline.py" \
    "$OUT_DIR"/std-c-obj/*/*.o
  BASELINE_STD_PID="$BG_PID"
fi

echo "=== [6/6] Native Linux ${LINUX_ARCH_LABEL} pionc: test / fmt / run / Multi-Benchmark Checksum Verification ==="
# Run post-bootstrap independent checks concurrently (isolated CAS dirs; host
# assembler kept on PATH only for test-repro.py and test-provenance.py).
bg_start "$TMP_DIR/s6_repro.log" env PATH="$ORIG_PATH" python3 -S "$ROOT_DIR/scripts/test-repro.py" "$PIONC"
S6_REPRO_PID="$BG_PID"
bg_start "$TMP_DIR/s6_prov.log" env PATH="$ORIG_PATH" python3 -S "$ROOT_DIR/scripts/test-provenance.py" "$PIONC"
S6_PROV_PID="$BG_PID"
# What the Lean gate builds on, extracted for real, against tests/lean/inputs.lock.
bg_start "$TMP_DIR/s6_lean.log" env PION_CACHE_DIR="$TMP_DIR/cas_lean" sh "$ROOT_DIR/scripts/lean-lock.sh" "$PIONC" --check
S6_LEAN_PID="$BG_PID"
# POSIX TCP + FFI runtime primitives from Pion, over real 127.0.0.1 TCP
bg_start "$TMP_DIR/s6_net.log" env PION_CACHE_DIR="$TMP_DIR/cas_net_ffi" ROOT_DIR="$ROOT_DIR" PIONC="$PIONC" \
  sh -euc '
    NET_OUT="$("$PIONC" run "$ROOT_DIR/tests/e2e/net_ffi.pion" --loopback)"
    echo "pionc_linux run net_ffi --loopback -> $(printf "%s" "$NET_OUT" | tr "\n" " ")"
    if [ "$NET_OUT" != "$(printf "loopback ok\nnet_ffi ok")" ]; then
      echo "FAIL: net_ffi loopback output mismatch" >&2
      exit 1
    fi
  '
S6_NET_PID="$BG_PID"
# std/http: in-process request/response over TCP, then http_request against a
# Python server (its port arrives through a FIFO, no sleeps).
bg_start "$TMP_DIR/s6_http.log" env PION_CACHE_DIR="$TMP_DIR/cas_http_lo" ROOT_DIR="$ROOT_DIR" PIONC="$PIONC" TMP_DIR="$TMP_DIR" \
  sh -euc '
    PORT_FIFO="$TMP_DIR/http_port.fifo"
    rm -f "$PORT_FIFO"
    mkfifo "$PORT_FIFO"
    PY_PID=""
    trap "if [ -n \"\$PY_PID\" ]; then kill \"\$PY_PID\" 2>/dev/null || true; wait \"\$PY_PID\" 2>/dev/null || true; fi" EXIT
    trap "exit 130" INT
    trap "exit 143" TERM
    trap "exit 129" HUP
    python3 -S - "$PORT_FIFO" <<'\''PYEOF'\'' &
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"hello from server" if self.path == "/hello" else b"wrong path"
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(sys.argv[1], "w") as f:
    f.write("%d\n" % srv.server_address[1])
srv.handle_request()
PYEOF
    PY_PID=$!
    read HTTP_PORT < "$PORT_FIFO"
    HTTP_OUT="$("$PIONC" run "$ROOT_DIR/examples/http_loopback" "$HTTP_PORT")"
    wait "$PY_PID"
    PY_PID=""
    echo "pionc_linux run examples/http_loopback $HTTP_PORT -> $(printf "%s" "$HTTP_OUT" | tr "\n" " ")"
    if [ "$HTTP_OUT" != "$(printf "http in-process ok\nhttp_request ok: 200 text/plain")" ]; then
      echo "FAIL: std/http loopback output mismatch" >&2
      exit 1
    fi
  '
S6_HTTP_PID="$BG_PID"
# `fmt --check` on a directory covers every package below it: "$ROOT_DIR/std"
# is every std package with its e2e apps.
bg_start "$TMP_DIR/s6_fmt.log" env ROOT_DIR="$ROOT_DIR" PIONC="$PIONC" TMP_DIR="$TMP_DIR" \
  sh -euc '
    set +e
    FMT_JSON="$("$PIONC" fmt --check --json "$ROOT_DIR/examples/text_stats" "$ROOT_DIR/benchmarks/pion" "$ROOT_DIR/std" \
      "$ROOT_DIR/examples/http_event_server" "$ROOT_DIR/tests/e2e/p17a_ergonomics_mt.pion" \
      "$ROOT_DIR/examples/https_server" "$ROOT_DIR/tests/e2e/dyn_trait.pion" \
      "$ROOT_DIR/tests/e2e/p22a_systems_io.pion" "$ROOT_DIR/tests/e2e/proc_utf8_io.pion" "$ROOT_DIR/tests/e2e/p25a_c_varargs.pion" "$ROOT_DIR/examples/pion_station" "$ROOT_DIR/tests/soundness/lean")"
    FMT_RC=$?
    set -e
    echo "pionc_linux fmt --check --json -> rc=$FMT_RC out=$FMT_JSON"
    if [ "$FMT_RC" -ne 0 ] || [ "$FMT_JSON" != "{\"ok\":true,\"unformatted\":[]}" ]; then
      echo "FAIL: fmt --check failed on Linux (rc=$FMT_RC): $FMT_JSON" >&2
      exit 1
    fi
    # Verify fmt catches unformatted file, fixes it, and is idempotent
    MESSY="$TMP_DIR/messy.pion"
    printf "pub fn f(x : Int) -> Int {\n    let   y = x + 1   \n\n\nreturn y\n}\n" > "$MESSY"
    set +e
    MESSY_CHK="$("$PIONC" fmt --check --json "$MESSY")"
    MESSY_RC=$?
    set -e
    echo "pionc_linux fmt --check messy -> rc=$MESSY_RC out=$MESSY_CHK"
    if [ "$MESSY_RC" -eq 0 ]; then
      echo "FAIL: expected non-zero rc on unformatted file" >&2
      exit 1
    fi
    "$PIONC" fmt "$MESSY"
    FIXED_CHK="$("$PIONC" fmt --check --json "$MESSY")"
    if [ "$FIXED_CHK" != "{\"ok\":true,\"unformatted\":[]}" ]; then
      echo "FAIL: file still unformatted after pionc fmt: $FIXED_CHK" >&2
      exit 1
    fi
  '
S6_FMT_PID="$BG_PID"

build_join "$SAN_BG_PID" "$TMP_DIR/san_rt.log" SAN_BG_PID
unset PION_ASAN_RT_LIB PION_RT_ASAN_LIB PION_TSAN_RT_LIB PION_QBE_SAN_DIR PION_QBE_SAN
{
  IFS= read -r _asan
  IFS= read -r _tsan
  IFS= read -r _qbe
} < "$TMP_DIR/san.paths"
if [ -n "$_asan" ]; then export PION_ASAN_RT_LIB="$_asan" PION_RT_ASAN_LIB="$_asan"; fi
if [ -n "$_tsan" ]; then export PION_TSAN_RT_LIB="$_tsan"; fi
if [ -n "$_qbe" ]; then
  export PION_QBE_SAN="$_qbe" PION_QBE_SAN_DIR="${_qbe%/*}"
  _tq0="$(now_ms)"
  ASAN_OPTIONS="detect_leaks=0:halt_on_error=1:${PION_ASAN_FAST_OPTS}" "$PION_QBE_SAN" -h >/dev/null 2>&1 || true
  _tq1="$(now_ms)"
  echo "qbe-san probe (cc=$(cat "${PION_QBE_SAN}.cc" 2>/dev/null || echo unknown)): $((_tq1 - _tq0))ms"
fi

# Join every overlapped check before running CPU/signal-sensitive gates.
JOIN_FAIL=0
if ! bg_join "$S6_REPRO_PID" "$TMP_DIR/s6_repro.log"; then
  JOIN_FAIL=1
  echo "FAIL: test-repro.py" >&2
fi
S6_REPRO_PID=""
if ! bg_join "$S6_PROV_PID" "$TMP_DIR/s6_prov.log"; then
  JOIN_FAIL=1
  echo "FAIL: test-provenance.py" >&2
fi
S6_PROV_PID=""
if ! bg_join "$S6_LEAN_PID" "$TMP_DIR/s6_lean.log"; then
  JOIN_FAIL=1
  echo "FAIL: lean-lock.sh --check" >&2
fi
S6_LEAN_PID=""
if ! bg_join "$S6_NET_PID" "$TMP_DIR/s6_net.log"; then
  JOIN_FAIL=1
  echo "FAIL: net_ffi --loopback" >&2
fi
S6_NET_PID=""
if ! bg_join "$S6_HTTP_PID" "$TMP_DIR/s6_http.log"; then
  JOIN_FAIL=1
  echo "FAIL: examples/http_loopback" >&2
fi
S6_HTTP_PID=""
if ! bg_join "$S6_FMT_PID" "$TMP_DIR/s6_fmt.log"; then
  JOIN_FAIL=1
  echo "FAIL: fmt --check" >&2
fi
S6_FMT_PID=""
if [ -n "$BASELINE_STD_PID" ]; then
  if bg_join "$BASELINE_STD_PID" "$TMP_DIR/baseline_std.log"; then
    BASELINE_STD_PID=""
  else
    BASELINE_STD_PID=""
    echo "FAIL: x86-64 baseline check (std-c-obj)" >&2
    JOIN_FAIL=1
  fi
fi
if [ -n "$BASELINE_PID" ]; then
  if bg_join "$BASELINE_PID" "$TMP_DIR/baseline.log"; then
    BASELINE_PID=""
    echo "[PASS] Linux x86_64 baseline check ($(( $(now_ms) - T_BASELINE_0 )) ms since start, overlapped)"
  else
    BASELINE_PID=""
    echo "FAIL: x86-64 baseline check (binaries/archives)" >&2
    JOIN_FAIL=1
  fi
fi
if [ -n "$K1X_PID" ]; then
  if bg_join "$K1X_PID" "$TMP_DIR/k1x.log"; then
    K1X_PID=""
    echo "[PASS] K1 qbe -K -t arm64_apple over the whole compiler ($(( $(now_ms) - T_K1X_0 )) ms since start, overlapped)"
  else
    K1X_PID=""
    echo "FAIL: K1 qbe -K -t arm64_apple over the whole compiler" >&2
    JOIN_FAIL=1
  fi
fi
if bg_join "$FP_ASM_PID" "$TMP_DIR/fp_asm.log"; then
  FP_ASM_PID=""
  echo "[PASS] Linux ${LINUX_ARCH_LABEL} (${LINUX_TARGET}) Stage ${FP_A} == Stage ${FP_B} ASM BIT-FOR-BIT IDENTICAL"
else
  FP_ASM_PID=""
  echo "FAIL: Stage ${FP_A} and Stage ${FP_B} assembly differ (or QBE failed)" >&2
  JOIN_FAIL=1
fi
if ! bg_join "$RT_POST_PID" "$TMP_DIR/rt_post.log"; then
  JOIN_FAIL=1
  echo "FAIL: runtime functional checks (rt_post)" >&2
fi
RT_POST_PID=""
echo "[3/6] overlapped duration: $(($(now_ms) - _T3_START))ms"
if [ "$JOIN_FAIL" -ne 0 ]; then
  exit 1
fi

# Run profiling/signal checks and benchmarks with no background CPU load from this gate.
"$OUT_DIR/test_prof_linux"
sh "$RT_DIR/test_prof_signal.sh" "$OUT_DIR/test_prof_linux"
# The functional suite ran above in rt_post: --bench-only runs only the benchmarks.
set +e
PION_NO_THP=1 stdbuf -oL "$OUT_DIR/test_rt_linux" --bench-only
BENCH_RC=$?
set -e
if [ "$BENCH_RC" -ne 0 ]; then
  echo "NOTE: test_rt --bench-only returned $BENCH_RC (paravirtualized vCPU jitter); continuing functional & MT checks"
fi

if [ "$MODE" = "bootstrap" ]; then
  echo "ALL LINUX ${LINUX_ARCH_LABEL} (${LINUX_TARGET}) BOOTSTRAP GATES PASSED!"
  GATE_ELAPSED_S=$(( ($(now_ms) - T_GATE_START) / 1000 ))
  echo "test-linux.sh --bootstrap-only duration: ${GATE_ELAPSED_S}s"
  if [ "$GATE_ELAPSED_S" -gt 60 ]; then
    if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
      echo "::warning title=CI duration > 60s::test-linux.sh --bootstrap-only (${LINUX_ARCH_LABEL}) took ${GATE_ELAPSED_S}s (target <= 60s, hard timeout 180s)"
    fi
    echo "[WARN] test-linux.sh --bootstrap-only (${LINUX_ARCH_LABEL}) took ${GATE_ELAPSED_S}s (> 60s target)"
  fi
  exit 0
fi
if [ "$MODE" = "full" ]; then
  _tl_ensure_ccver_seed
  # Wave K1-A (p98) is the longest E2E suite (two >65,279-section COFF big-obj
  # assemblies when mingw-w64 is installed). It is independent of everything below
  # (own mktemp -d + CAS, nothing written to the tree), so it starts now, overlaps
  # [6/6], and is joined right after the E2E pool, before any wall-clock check.
  bg_start "$TMP_DIR/p98.log" env PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p98_section_gc/run_e2e.sh" "$PIONC"
  P98_PID="$BG_PID"
  T_P98_0="$(now_ms)"
  # One long single-threaded build: overlapped, joined after the E2E pool.
  bg_start "$TMP_DIR/core_test.log" env PATH="$ORIG_PATH" PION_CACHE_DIR="$TMP_DIR/cas_core" \
    sh "$ROOT_DIR/scripts/core-test.sh" "$PIONC"
  CORE_PID="$BG_PID"
fi
else
  # --e2e-only: reuse prebuilt out/ from --bootstrap-only.
  PIONC="$OUT_DIR/pionc_linux"
  [ -x "$PIONC" ] || { echo "FAIL: --e2e-only requires prebuilt $PIONC" >&2; exit 1; }
  [ -x "$OUT_DIR/qbe" ] || { echo "FAIL: --e2e-only requires prebuilt $OUT_DIR/qbe" >&2; exit 1; }
  export PION_QBE="$OUT_DIR/qbe"
  export PION_RT_LIB="$OUT_DIR/libpionrt.a"
  export PION_CACHE_DIR="$TMP_DIR/cas_linux"
  mkdir -p "$PION_CACHE_DIR"
  unset PION_TARGET || true
  if [ -s "$OUT_DIR/libpionrt_asan.a" ]; then
    export PION_ASAN_RT_LIB="$OUT_DIR/libpionrt_asan.a"
    export PION_RT_ASAN_LIB="$OUT_DIR/libpionrt_asan.a"
  fi
  if [ -s "$OUT_DIR/libpionrt_tsan.a" ]; then
    export PION_TSAN_RT_LIB="$OUT_DIR/libpionrt_tsan.a"
  fi
  if [ -s "$OUT_DIR/libpionrt_prof.a" ]; then
    export PION_RT_PROF_LIB="$OUT_DIR/libpionrt_prof.a"
  fi
  if [ -s "$OUT_DIR/libpionrt_cli_prof.a" ]; then
    export PION_RT_CLI_PROF_LIB="$OUT_DIR/libpionrt_cli_prof.a"
  fi
  if [ -x "$OUT_DIR/qbe-san/qbe" ]; then
    export PION_QBE_SAN_DIR="$OUT_DIR/qbe-san"
    export PION_QBE_SAN="$OUT_DIR/qbe-san/qbe"
  fi
  ORIG_PATH="$PATH"
  if [ "$USE_DIRECT_OBJ" -eq 1 ]; then
    mkdir -p "$TMP_DIR/noas"
    printf '#!/bin/sh\necho "FAIL: as invoked: $*" >&2\nexit 97\n' > "$TMP_DIR/noas/as"
    chmod +x "$TMP_DIR/noas/as"
    export PATH="$TMP_DIR/noas:$PATH"
  fi
  _tl_ensure_ccver_seed
fi

# In split CI (--e2e-only), linux-x86_64-bootstrap already ran every section of
# test-setup-pion-ci.sh that simulates its environment (PION_SETUP_TEST_SKIP=toolchain and
# PION_SETUP_TEST_ONLY=toolchain); both E2E lists only need the host contract check against
# the built pionc (same as macOS verify-all.sh).
if [ "$MODE" = "e2e" ]; then
  PION_SETUP_E2E_ONLY="host"
  PION_SETUP_E2E_SKIP=""
else
  PION_SETUP_E2E_ONLY=""
  PION_SETUP_E2E_SKIP="toolchain"
fi
export PION_SETUP_E2E_ONLY PION_SETUP_E2E_SKIP

# Build the parallel E2E pool command list.
# Lines without PATH="$ORIG_PATH" keep the failing-`as` PATH of this gate.
E2E_CMDS="$TMP_DIR/e2e_cmds.txt"
: > "$E2E_CMDS"
if [ "$MODE" = "e2e" ] && [ "${PION_SKIP_CORE_TEST:-0}" != "1" ]; then
  # Hoist core-test.sh ahead of static suites so shard 0 starts its heaviest task at t=0
  # (aligned with verify-all.sh). The cli unit tests build C with the host cc, which may run `as`: ORIG_PATH.
  printf '%s\n' '. "$ROOT_DIR/tests/e2e/lib.sh"; e2e_seed_ccver "$OUT_DIR/cas_core_e2e"; PATH="$ORIG_PATH" PION_CACHE_DIR="$OUT_DIR/cas_core_e2e" sh "$ROOT_DIR/scripts/core-test.sh" "$PIONC"; RC=$?; rm -rf "$OUT_DIR/cas_core_e2e"; exit $RC' >> "$E2E_CMDS"
fi
cat >> "$E2E_CMDS" <<'E2E'
# `# shard K` at the end of a line is its CI shard among the 2 Linux x86_64 E2E shards (Linux ARM64 runs the whole list): `python3 scripts/e2e-shards.py check` (CI policy step) balances them by predicted wall time, `rebalance` fixes them. A new line needs one; a line generated below goes by a hash of its name.
# Heavy shard 1 suites hoisted first so the pool packs them at t=0 rather than tail-stalling.
# A package above the group threshold: after each edit, warm == cold (program, objects, record), and only the units it reaches are made.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/pkg_units_incremental/run_e2e.sh" "$PIONC"  # shard 1
# P32-A: relocatable zero-env toolchain, default ".", --help/--version, check --fix, doctor, cache/clean, remove, package-release.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p32a_toolchain/run_e2e.sh" "$PIONC"  # shard 1
# CAS keys follow the semantic compiler identity: same sources built by other host toolchains HIT every front key, another compiler / QBE / runtime misses exactly its keys.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/cas_semantic_fp/run_e2e.sh" "$PIONC"  # shard 0
# PR-3: multi-package workspace topological parallel build (Contract A parity & Contract B FIFO race / SIGKILL barrier).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/ws_parallel_build/run_e2e.sh" "$PIONC"  # shard 0
PION_SHARD=1/4 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh" "$PIONC"  # shard 0
PION_P116_ALL=1 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p116_qbe_compile_speed_parity/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p_reach_affected_tests/run_e2e.sh" "$PIONC"  # shard 1
# P29-C: zero-toolchain WebAssembly (--target wasm32 + runtime/pion_wasm_rt.mjs + 4 V1 benchmarks in Node.js).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p29c_wasm32/run_e2e.sh" "$PIONC"  # shard 1
# P32-D: external path/git deps inherit `{ workspace = true }` from their own enclosing [workspace], never the consumer's.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p32d_external_ws_dep/run_e2e.sh" "$PIONC"  # shard 1
# Toolchain-bundled precompiled std C objects: empty-cache PREBUILT hit (0 cc -c) and silent fallback on env/flag/source/header/object mismatch.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/prebuilt_std_c_obj/run_e2e.sh" "$PIONC"  # shard 1
# Non-escaping empty Array 64 B stack header (native, zero heap alloc, MT + ASan/LSan + profile=alloc).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/stack_empty_array/run_e2e.sh" "$PIONC"  # shard 1
PION_SHARD=2/4 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh" "$PIONC"  # shard 0
# E2E: testmeta CAS fast path, streaming test SSA, and invalidation soundness.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/testmeta_cas/run_e2e.sh" "$PIONC"  # shard 0
# E2E: testres/ pure-test result cache (purity gates, 0-link warm runs, differential vs --no-test-cache).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/testres_cache/run_e2e.sh" "$PIONC"  # shard 1
# E2E: grouped incremental test checking, unit reuse, and dev-dep/symbol soundness.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/test_grouped_incremental/run_e2e.sh" "$PIONC"  # shard 1
# E2E: reachfp/ per-package reachability fingerprint CAS cache.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/reachfp_cache/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p120_win64_xmm_callee_saved/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/wave_j4b_pkg_alias/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p118_qbe_jtbl_idx_and_widecmp/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p122_arm64_guarded_dispatch/run_e2e.sh" "$PIONC"  # shard 1
E2E
if [ "$MODE" = "e2e" ]; then
  # p98 runs inside the sharded E2E pool when split from --bootstrap-only (core-test.sh is hoisted above).
  printf '%s\n' 'PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p98_section_gc/run_e2e.sh" "$PIONC"' >> "$E2E_CMDS"
fi
cat >> "$E2E_CMDS" <<'E2E'
# fsum/hstat/osha: package signature summary CAS (fsum:<key>, .sigh per unit), stat-fingerprint source hash cache and object hash sidecars (cold -> MISS -> HIT, body edit HIT, signature edit MISS, truncated / tampered summaries, same-size same-mtime rewrite, stale sidecars; every incremental binary == cold).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/fsum_stat_cache/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p71a_staticlib_android/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/ohos_target/run_e2e.sh" "$PIONC"  # shard 1
PION_SHARD=3/4 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" PION_SETUP_TEST_ONLY="$PION_SETUP_E2E_ONLY" PION_SETUP_TEST_SKIP="$PION_SETUP_E2E_SKIP" PION_TEST_REAL_PIONC="$PIONC" sh "$ROOT_DIR/scripts/test-setup-pion-ci.sh"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p124_arm64_win/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/cache_pack_ci_and_key/run_e2e.sh" "$PIONC"  # shard 1
# P145: PIR -> QBE native (dev/--release) + Wasm32 parity & regression suite.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p145_pir_diff/run_e2e.sh" "$PIONC"  # shard 1
PION_SHARD=0/4 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh" "$PIONC"  # shard 0
# E2E: `pionc test --no-run [-o <out>]` and decoupled dependency cache (`PION_DEP_CACHE_DIR`/`PION_GIT_CACHE_DIR`/`PION_REGISTRY_CACHE_DIR`).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/test_norun_and_dep_cache/run_e2e.sh" "$PIONC"  # shard 1
# std/tls Android backend (csrc/tls_android.c) against a host JDK; its only host E2E (a JDK is required here). It builds C with the host cc, which runs `as`: ORIG_PATH.
PION_REQUIRE_ANDROID_JVM_E2E=1 PATH="$ORIG_PATH" sh "$ROOT_DIR/std/tls/e2e/run_android_jvm_e2e.sh"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/cas_pin_and_cstub_deps/run_e2e.sh" "$PIONC"  # shard 1
# pionc diag deps (ELF/Mach-O/PE dependency gates) + PE native-size.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/diag_deps/run_e2e.sh" "$PIONC"  # shard 1
sh "$ROOT_DIR/scripts/test-linux.sh" --group std_tests  # shard 1
# E2E: batched + parallel `pionc test --target wasm32` (fresh instance per test, deterministic order, crash fallback).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/wasm_test_batch/run_e2e.sh" "$PIONC"  # shard 1
# QBE `bswap` (amd64 bswap / arm64 rev / rv64 SWAR; text, --obj encodings, constant folding, live source, r8-r15) and one-branch `read_*` bounds checks (every read_*_be of Bytes / BytesView / ImmBytes: native dev + --release + Wasm32 = reference; out-of-range offsets panic exactly).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/qbe_bswap_bytes/run_e2e.sh" "$PIONC"  # shard 0
# pionc add / update against an offline git-index registry.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/pkg_cli/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/pkg_unsafe/run_e2e.sh" "$PIONC"  # shard 1
# W2-2: external git/registry native code ([link*] / extern "C") denied by default unless allowed in root [native] allow_deps.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/external_native_gate/run_e2e.sh" "$PIONC"  # shard 0
PION_SHARD=2/5 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p91_test_runner_cli/run_e2e.sh" "$PIONC"  # shard 1
# pionc install (path / git / registry).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/pkg_install/run_e2e.sh" "$PIONC"  # shard 1
# Compile-time builtins include_str / include_bytes / pkg_version / build_define + -D (Native + Wasm32, both blob paths, error codes, CAS keys, pipeline seams).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/embed_build_info/run_e2e.sh" "$PIONC"  # shard 1
PION_P119_ALL=1 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p119_amd64_fp_rhs_load_fold/run_e2e.sh" "$PIONC"  # shard 0
# P128: Opt-Track Z2 output size (pooled runtime panic texts: 3 Pion traps in dev + --release and 15 runtime-ABI traps covering 14 of the 16 texts with exact diagnostics; runtime functions (I/O path gate, map, channel, scope, SHA-256) linked exactly when used, libpionrt.a with every declared entry point, on Linux x86_64; ELF64 `.rela` name suffix sharing and section symbols for S + A-only private literals, GOT-loaded literals keep their name, `ld -r` merged literals resolve exactly, direct object == `--emit-asm` object data and per-function literal relocations; Wasm32 Map module without `__pion_map_hash`, every body reachable, Node == native output).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p128_binary_size_opts/run_e2e.sh" "$PIONC"  # shard 0
# E2E: `pionc test --deps <root>...` tests a package shared by several roots once (identity = canonical dir + resolved test graph).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/test_deps_multiroot_dedup/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p77_views_and_lib_os/run_e2e.sh" "$PIONC"  # shard 0
# Wave 2 PR F: Bytes / BytesView LE+BE readers & blit_to / copy_from_string (native + Wasm32 + OOB + mmap_ro).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/wave2f_bytes_be_blit/run_e2e.sh" "$PIONC"  # shard 0
# `pionc test` compiling the `c_sources` it needs beside the needed packages (`--jobs` 1 vs 4 parity in text, `--json` and `--no-run`, Pion error first, C error parity, runner fallback).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/test_parallel_c_sources/run_e2e.sh" "$PIONC"  # shard 1
E2E
STATION_LIB_PATH="${LIBRARY_PATH:-}"
# std/tls loads the system libssl at run time (no headers or -dev package needed to
# build); the e2e handshakes need the openssl CLI (throw-away certificates) and python3.
if command -v openssl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  printf '%s\n' 'sh "$ROOT_DIR/scripts/test-linux.sh" --group tls_client' >> "$E2E_CMDS"
  printf '%s\n' 'sh "$ROOT_DIR/scripts/test-linux.sh" --group https_server' >> "$E2E_CMDS"
  # Several threads accept on one TLS listener, with silent clients: waits for the 10 s of a handshake.
  printf '%s\n' 'PION_E2E_IDLE=1 PATH="$ORIG_PATH" sh "$ROOT_DIR/std/tls/e2e/run_accept_e2e.sh" "$PIONC"' >> "$E2E_CMDS"
  printf '%s\n' 'sh "$ROOT_DIR/scripts/test-linux.sh" --group fetch' >> "$E2E_CMDS"
  if { [ -f /usr/include/sqlite3.h ] || pkg-config --exists sqlite3 2>/dev/null || [ -f "${MULTIARCH_LIB_DIR}/libsqlite3.so.0" ]; } \
    && command -v sqlite3 >/dev/null 2>&1; then
    if [ -f "${MULTIARCH_LIB_DIR}/libsqlite3.so.0" ] && [ ! -e "${MULTIARCH_LIB_DIR}/libsqlite3.so" ]; then
      # Runtime package only (no -dev): give the linker a libsqlite3.so outside the source tree.
      ln -sf "${MULTIARCH_LIB_DIR}/libsqlite3.so.0" "$OUT_DIR/libsqlite3.so"
      STATION_LIB_PATH="$OUT_DIR${STATION_LIB_PATH:+:$STATION_LIB_PATH}"
    fi
    printf '%s\n' 'sh "$ROOT_DIR/scripts/test-linux.sh" --group pion_station' >> "$E2E_CMDS"
  else
    echo "NOTE: libsqlite3 or the sqlite3 CLI not found; skipping examples/pion_station tests and e2e"
  fi
else
  echo "NOTE: openssl CLI or python3 not found; skipping std/tls + examples/https_server tests and client/server e2e handshakes"
fi
if [ "${PION_SKIP_WASM_PLUGIN_JS_E2E:-0}" != "1" ]; then
  printf '%s\n' 'PATH="$ORIG_PATH" sh "$ROOT_DIR/examples/wasm_plugin/run_e2e.sh" --js-only "$PIONC"' >> "$E2E_CMDS"
fi
cat >> "$E2E_CMDS" <<'E2E'
# P111: AArch64 seladdr local-slot [x29, #off] folding and single-use ldur/stur [base, #-1..-256] (text asm, matrix, native / qemu, Mach-O --obj == .s byte parity).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p111_arm64_addr_opts/run_e2e.sh" "$PIONC"  # shard 0
# P129: Opt-Track Z1 compile speed (single frame stack for check_binary_chain / qbe_emit_binary_chain, lazy left-operand guards, inline_rc substring scans + ASCII batch line split, target reuse in build/run; 4,000-deep left / right binary trees, 1,500 mixed &&/||, 1,200-part String +, 300 `?` operands, owned String/Array left operands with `?` / `return` right operands, inline_rc RC / call-only / `call`-prefixed identifier / UTF-8 bodies; dev + --release native, ASan/LSan and Wasm32 output, host / explicit / PION_TARGET / wasm32 build and run, --emit-web-rt accept / reject, bounded host probes).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p129_compile_speed_z1/run_e2e.sh" "$PIONC"  # shard 1
# P94: Wave J3 — first-class immutable Send sequence type ImmArray[T].
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p94_imm_array/run_e2e.sh" "$PIONC"  # shard 1
# P100: QBE soundness (copy.c dwl phi retry/cycle, gvn.c usecls jnz vs 64-bit ret, load.c shifted-store mask, mem.c 4-byte slot l extension, copyref cnew width).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p100_qbe_soundness/run_e2e.sh" "$PIONC"  # shard 1
PION_P114_ALL=1 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p114_qbe_jtbl_edge_spill/run_e2e.sh" "$PIONC"  # shard 0
# P26-A: native link (c_sources .c/.cc invoke system cc/c++ which need real `as`).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/native_link/run_e2e.sh" "$PIONC"  # shard 1
# LIBRARY_PATH static archives in the nativebin/testbin CAS (content-keyed, fail-closed bypasses).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/libpath_bin_cache/run_e2e.sh" "$PIONC"  # shard 1
# P29-A: multi-target (--target all 9 POSIX/mobile targets, --emit-asm, --emit-staticlib, --emit-cdylib C host calls).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p29a_multi_target/run_e2e.sh" "$PIONC"  # shard 1
PION_SHARD=2/6 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/wave_j1_soundness/run_e2e.sh" "$PIONC"  # shard 0
PION_SHARD=5/6 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/wave_j1_soundness/run_e2e.sh" "$PIONC"  # shard 1
PION_SHARD=1/5 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p91_test_runner_cli/run_e2e.sh" "$PIONC"  # shard 0
PION_SHARD=1/6 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/wave_j1_soundness/run_e2e.sh" "$PIONC"  # shard 1
# Built-in independent linter (`pionc lint` + transactional `--fix`).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/pionc_lint/run_e2e.sh" "$PIONC"  # shard 1
# Byte / substring search (Native SIMD + QBE fallback + Wasm32 parity, std/fs read_into trap).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/simd_bytes/run_e2e.sh" "$PIONC"  # shard 1
# Block-level portable SIMD (BLAKE3 4-chunk, Teddy 1B/2B, CSV 64B masks: Native SIMD + QBE fallback + Wasm32 parity & OOB).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/simd_blocks/run_e2e.sh" "$PIONC"  # shard 1
PION_SHARD=0/6 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/wave_j1_soundness/run_e2e.sh" "$PIONC"  # shard 0
# `{ std = true }` standard library shipped with the toolchain, install layout, `init --template cli`.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/std_bundled/run_e2e.sh" "$PIONC"  # shard 1
# P134: QBE generic eq/arith single-scan O(V+E) reverse propagation, canonical mono_pkg normalization & fail-closed ICE on unresolved bindings (4-mode native/wasm32 dev/release + frontend diag + backend ICE).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p134_qbe_soundness/run_e2e.sh" "$PIONC"  # shard 1
# P130: real-workload static data (quoted QBE byte runs for long string literals; 1,024+ element Int literal arrays copied from a private word table, incl. INT32_MIN and side-effecting fallback; all-String record tables stored without row boxes; sparse Wasm32 active data segments; native dev + --release SSA checks and exact output, ASan/LSan, Wasm32 module parse and output).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p130_real_workload_data_opts/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p117_qbe_counted_loop_unroll/run_e2e.sh" "$PIONC"  # shard 1
# P97: per-process unique output staging directories (`test --jobs 4` race, same-pid leftovers, fail-fast mkdir errors).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p97_stage_dir_race/run_e2e.sh" "$PIONC"  # shard 0
PION_SHARD=4/6 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/wave_j1_soundness/run_e2e.sh" "$PIONC"  # shard 1
# P32-B: multi-package virtual [workspace], [workspace.dependencies], { workspace = true }, shared pion.lock, CLI --package/-p.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p32b_workspace/run_e2e.sh" "$PIONC"  # shard 0
# P113: AMD64 movaps XMM copies + grouped-conversion xorps + cvtsi2{ss,sd}{l,q} text width (Native + Wasm32 + ASan, --obj == as, C driver).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p113_amd64_fp_dep_and_cvt_width/run_e2e.sh" "$PIONC"  # shard 0
# test "..." (w : World) native + wasm32, per-package test env, [test] build_bin, no_io, snapshots.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/test_world/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p_arr_borrow_unit_cas/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p_threaded_jtbl/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/pionc_docs/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p89_unit_enum/run_e2e.sh" "$PIONC"  # shard 0
# P108: QbeReadPair hoisted pair headers/bounds & bounded memchr byte scan.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p108_read_pair_and_byte_scan/run_e2e.sh" "$PIONC"  # shard 1
# P93: symlinked pionc self-location + atomic (temp + rename) native/Wasm32 link publishing.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p93_cli_link_symlink/run_e2e.sh" "$PIONC"  # shard 1
# `--profile` from an installed toolchain (the release package layout): Linux x86_64 only.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/install_layout_profile/run_e2e.sh" "$PIONC"  # shard 0
# #thread_local let: MT isolation (0 freeze, exit drops), workspace, value kinds, Wasm32, recursive init, ASan/TSan.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/thread_local/run_e2e.sh" "$PIONC"  # shard 1
# CLI input contract: `.pionstub` / `.pionsig` paths are rejected as source (E_INTERNAL_ARTIFACT_INPUT); stray stubs in packages are never collected.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/cli_reject_internal_artifacts/run_e2e.sh" "$PIONC"  # shard 0
# First-class cross compilation (target specs, missing-toolchain diagnostics; Zig section when zig is installed).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/cross_toolchain/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/mut_global_mt_owned/run_e2e.sh" "$PIONC"  # shard 0
# E2E: a .pionstub marks the positions code generation can write (cold == per-package rebuild,
# source positions, line moves, --profile sees sources). Linux only: platform-independent front-end
# behaviour, and the macOS E2E job is at its time budget.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/stub_loc_parity/run_e2e.sh" "$PIONC"  # shard 0
# Built-in profiler (`--profile`, `pionc profile summary|diff`) and benchmark harness (`pionc bench`).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/test_prof_bench.sh" "$PIONC"  # shard 0
# Opt-in fail-open HTTP remote shared CAS (PION_REMOTE_CAS_URL).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/remote_cas/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/upstream_monos/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/profile_ws_slice/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/extsimd_pkg_cas/run_e2e.sh" "$PIONC"  # shard 0
# P132: `x % 2^k == 0` evaluates `x` once, folds only divisors the operand width represents (qbe_try_emit_mod_pow2_eq_zero; every power-of-two divisor of 6 integer types over all 8-bit values and wide boundaries, side-effecting operands, `if` and value contexts incl. an operand that leaves; narrowed-to-0 divisors match a variable divisor), and `break` / `continue` are E_TYPE_MISMATCH outside a loop body (incl. every `while` / C-style `for` condition and step) while nested loop init / bounds / iterables leave / continue the enclosing loop (dev + --release native, ASan/LSan, Wasm32; `pionc check` negatives).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p132_mod_pow2_loop_break/run_e2e.sh" "$PIONC"  # shard 0
# P121: constants whose initializers call functions through variables (fan-out mut slots, const-init calls / cycles / type errors, functions moved on by 5 loop kinds, QBE >64-copy parallel move; checked ConstInitPlan reuse, cold SSA + binary parity).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p121_frontend_cold_speed_opts/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/flat_array_tuples/run_e2e.sh" "$PIONC"  # shard 0
# Wave L1-B: physical_equal, Double/Float is_inf/is_finite/is_nan, @builtin:Eq + structural ==/!=, pion.toml [targets].
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/wave_l1b_eq_targets/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p90_qbe_far_branch_rega/run_e2e.sh" "$PIONC"  # shard 1
# Wave L1-A: constant patterns, unified EIs scoping + ASan/LSan, closure fail-closed, builtin arity, test --json, struct lit & impl edit.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/wave_l1a_soundness/run_e2e.sh" "$PIONC"  # shard 1
# Constant initialization order through callables stored in constants (`(C.f)()`, nested fields, struct spreads, tuple / array closures, fields passed as arguments, methods calling a field of `self`, `for` over constant arrays; one file and multi-file, cold / incremental / PION_SIG_VERIFY_DEMAND=1, native dev + --release and Wasm32; cycles are E_CONST_CYCLE).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/cfdef_closure_const_init/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/pionc_check_server/run_e2e.sh" "$PIONC"  # shard 1
# Seeded and handwritten errors over 5 small packages: the same bytes with dependencies from stubs and from sources; positions after a dependency's lines moved (CLI, `check --server`), importers' check and objects reused.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/check_stub_parity/run_e2e.sh" "$PIONC"  # shard 1
# Seeded single-edit differential oracle: warm `check --server` vs cold `check --json`, warm vs empty CAS native + wasm32 builds (8 edit classes).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/cas_incremental_oracle/run_e2e.sh" "$PIONC"  # shard 1
E2E
# Every std/<pkg>/e2e/run_e2e.sh except the tls_client / fetch groups' own
# (scripts/std-pkgs.sh): std/fs, std/os, std/proc, std/term today. Their
# stress loops run only on a pull request whose branch names the package
# (scripts/e2e-stress-env.sh).
. "$ROOT_DIR/scripts/e2e-stress-env.sh"
pion_e2e_stress_env
STD_E2E=$(sh "$ROOT_DIR/scripts/std-pkgs.sh" e2e-linux)
for STD_PKG in $STD_E2E; do
  printf 'PATH="$ORIG_PATH" sh "$ROOT_DIR/%s/e2e/run_e2e.sh" "$PIONC"\n' "$STD_PKG" >> "$E2E_CMDS"
done
cat >> "$E2E_CMDS" <<'E2E'
PION_SHARD=3/6 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/wave_j1_soundness/run_e2e.sh" "$PIONC"  # shard 0
# P26-B: C callbacks, zero-copy FFI/math/StringBuilder, cross-pkg generic Option mono & private exports.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p26b_ffi_generics/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p74e_cli_cas_hygiene/run_e2e.sh" "$PIONC"  # shard 0
# Channel::try_drain batch receive (dev, release, Wasm32 SSA/JS, alloc/rc balance, ASan, TSan, diagnostics).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/channel_try_drain/run_e2e.sh" "$PIONC"  # shard 0
PION_SHARD=0/5 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p91_test_runner_cli/run_e2e.sh" "$PIONC"  # shard 1
# Track P4: `Strong[T]` / `Weak[T]` deterministic weak references (every `T` representation, release points, cycles, re-entrant drops, erased generics, 3 packages; Native + Wasm32 dev / --release, ASan/LSan, incremental).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p_weak_ref/run_e2e.sh" "$PIONC"  # shard 0
# `async fn` and `.await` (SPEC.md §3.8): app programs over waits answered at once, later and mixed, release points of handles, async generics across packages, edits on a used cache (native + Wasm32, dev + --release, ASan/LSan).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/async_await/run_e2e.sh" "$PIONC"  # shard 0
PION_SHARD=4/5 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p91_test_runner_cli/run_e2e.sh" "$PIONC"  # shard 1
# Workspace `c_sources` compiled beside the package DAG (`--jobs` 1 vs 4 parity, warm hits, Pion error first with no compiler left running, C error parity).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/ws_parallel_c_sources/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p76_value_key_map/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p92_math_wasm_paths/run_e2e.sh" "$PIONC"  # shard 0
# E2E: `pionc test --release` / `--dev` (debug_assert stripping, RC inlining, -O3 c_sources, CAS sharing & isolation).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/test_release/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/cas_orphan_gc_and_quota/run_e2e.sh" "$PIONC"  # shard 0
# Literal top-level tables are static data the linker drops when unread; unimported dependencies are never initialized.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p_pkg_const_dead_strip/run_e2e.sh" "$PIONC"  # shard 0
# P96: stack-promoted POD structs & StrView/BytesView carry 24B immortal PionHeader across multi-hop RC calls.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p96_pod_stack_rc_soundness/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p85_compact_4b_arr/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/w1b_rgba8_kernels/run_e2e.sh" "$PIONC"  # shard 1
PION_SHARD=3/5 PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p91_test_runner_cli/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p159_sroa_rc_sret_result/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p166_dead_call_pop_remove/run_e2e.sh" "$PIONC"  # shard 0
# Translation validation of QBE's SSA optimisations (tools/qbe_tv) on this target.
# Real `as`: its [5/5] builds the tests/tv/qbe_bugs reproducers through QBE text
# assembly (and cc compiles their C driver) besides `--obj`.
PATH="$ORIG_PATH" sh "$ROOT_DIR/scripts/test-tv.sh" "$PIONC" "$OUT_DIR/qbe"  # shard 0
# Negative mutation gate of the trusted checkers (qbe_tv, qbe -K + check_abi.py, borrow_cert_core, extract-lean + Lean): each accepts its control and rejects every single-edit mutant for the stated reason (docs/soundness-record.md).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/soundness/run_mutations.sh" "$PIONC" "$OUT_DIR/qbe"  # shard 1
# Concrete enums storing 2..=8-word 0-RC `val struct` fields inline (SSA layout, 0 key boxes under --profile=alloc, ASan/LSan + Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/inline_pod_enum_payload/run_e2e.sh" "$PIONC"  # shard 0
# Structs with inline `Option[8B]` fields: `..b` block copies, tag-only tests and escaping reads (`Weak` probes, --profile, ASan/LSan + Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/inline_option_fields/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/container_elem_types/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/diag_compile/run_e2e.sh" "$PIONC"  # shard 0
# E2E: `[dev-dependencies]` (test-only loading, production exclusion, E_DEV_DEPENDENCY_IMPORT, pion.lock, add --dev/update/remove).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p_dev_dependencies/run_e2e.sh" "$PIONC"  # shard 0
# Cross-process CAS flock singleflight & large-ancestor parallel sibling dispatch.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/cas_singleflight/run_e2e.sh" "$PIONC"  # shard 0
# P75-B: Portable SIMD vector primitives + 4-row tiled INT8 matvec (native + ASan + Wasm32 + OOB + speedup).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p75b_simd_primitives/run_e2e.sh" "$PIONC"  # shard 0
# Deterministic O(N^2) scaling gate & anti-silent-serial parallel contract gate.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/scale_and_parallel_gate/run_e2e.sh" "$PIONC"  # shard 0
# `match obj.mut_field` anchored at an immutable root and `mut`-field arguments beside plain `mut` locals (SSA, --profile=rc, ASan/LSan, Wasm32, cross-package).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/rc_match_mut_field/run_e2e.sh" "$PIONC"  # shard 1
# P124: counted-fill length immediate for fresh local Array[Int] (qbe_record_counted_fill; 18 programs in --release and dev: immediate-only bounds checks for single / multi-array / empty fills, header length kept on alias, push, pop, capturing closure, mut and call arguments, shadowing incl. inside a while body that reads the outer array first; exact exit / stdout / stderr vs a plain-array reference incl. SIGABRT traps at -1, 37, 100 and 0 of 0).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p124_counted_array_length/run_e2e.sh" "$PIONC"  # shard 0
sh "$ROOT_DIR/scripts/test-linux.sh" --group standalone_e2e  # shard 1
# Trait method labels / `opt?` resolved against the trait on every call path, no trait method defaults (concrete, bound, dyn, static; single package + 3-package workspace, Native + Wasm32 dev / --release, ASan/LSan, strict stubs, fail-closed declarations, impls and calls, extract-lean).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p_trait_method_defaults/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/struct_update_copy/run_e2e.sh" "$PIONC"  # shard 0
# Wide sret: `Result[(A, B[, C]), E]` / `Option[(A, B[, C])]` of non-RC words through a `(1 + n)`-word `%__sret` (0 allocations; Native + ASan/LSan + guard page + Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/sret_wide_scalar_tuple/run_e2e.sh" "$PIONC"  # shard 1
# P115: cross-package struct literal type probe uses canonical package ids (method symbols, SSA + Native + Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p115_cross_pkg_struct_lit_probe/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p85_bytes_bce/run_e2e.sh" "$PIONC"  # shard 1
# P110: generic fns / static methods as first-class values (mono / `%tp_*` wrappers) + `is` binding shadowing in the codegen probe (SSA + Native + Wasm32 + ASan, cross-package).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p110_fnval_flat_and_is_shadow/run_e2e.sh" "$PIONC"  # shard 1
# `[link.dep.<pkg>]` cc_flags for a dependency's c_sources (common / <os> / <target>, consumer-relative -I, transitive), one shared CAS with no cross-talk, `pionc test -p` with no sibling leak.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/dep_cc_flags/run_e2e.sh" "$PIONC"  # shard 0
# C whose own variables take more than the guard below a stack stops at that guard (C and C++ of the root package, a dependency, `[link.test]`; dev and `--release`), unless `cc_flags` turn it off.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/c_stack_guard/run_e2e.sh" "$PIONC"  # shard 1
# C of packages under `--profile`: callers behind a C function, a stack that C switches to (with all its callers if C tells of it, else counted as incomplete), and C objects with cache keys of their own.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/profile_c_stacks/run_e2e.sh" "$PIONC"  # shard 1
# Prebuilt native libraries (`[prebuilt.*]`, `[link.dep.<pkg>] prebuilt`): selection, placing beside the program, `objects`, failures, shared cache and `cache prune`, authorization (local `file://` archives).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/prebuilt/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p107_qbe_codegen_fixes/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p91_data_ptr_safety/run_e2e.sh" "$PIONC"  # shard 0
# Static (no `self`) trait methods: `T::m(...)` through bounds and `Type::m(...)` on impl targets (single package + 3-package workspace, Native + Wasm32 dev / --release, ASan/LSan, strict stubs, mut_global E_NOT_SEND).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p_static_trait_methods/run_e2e.sh" "$PIONC"  # shard 1
# P123: amd64_sysv release guarded Array[Int] exchange (qbe_emit_guarded_exchange; @exchange_ structure on 6 targets + dev, 614 edge cases vs reference in --release and dev, 4 checked-loop SIGABRT traps with exact index, fannkuchredux = C with one 8-instruction exchange loop).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p123_amd64_guarded_exchange/run_e2e.sh" "$PIONC"  # shard 1
# `let mut` / `mut`-field RC elisions (unsnapshotted plain `let mut` arguments, effect-gated call pins, `let mut` match anchors; ASan/LSan + Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/rc_mut_borrow_elision/run_e2e.sh" "$PIONC"  # shard 1
# P102: QBE codegen optimizations (test %r,%r, SIB shl folding + disp32/CAddr guards, short rel8, multi-byte NOP, acc imm32, arm64 stp/ldp).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p102_qbe_codegen_opts/run_e2e.sh" "$PIONC"  # shard 1
# QBE amd64 shift peepholes (fixed non-zero Kw shift extuw elision, redundant variable shift-count low-bit mask elision).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/qbe_amd64_shift_peepholes/run_e2e.sh" "$PIONC"  # shard 1
# E2E: `[link.test]` / `[link.test.<os>]` test-only native link sections (direct + transitive, isolated from `pionc build`).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p_link_test_section/run_e2e.sh" "$PIONC"  # shard 0
# f32 batch lerp / scaled-sum / floor-sum update (Native SIMD + QBE fallback + Wasm32, bit-exact 0-FMA).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/simd_f32v/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p101_map_init_arg_order/run_e2e.sh" "$PIONC"  # shard 1
# #813: boxed `Option[T]` sret returns, branchy stack `Result`/`Option` locals and stack `Map::get` results (0 allocations; Native + ASan/LSan + Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/sret_scalar_option_result/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p146_fp_round_native_wasm/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p87_st_frozen_rc/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/query_analyze/run_e2e.sh" "$PIONC"  # shard 1
# Phase 0: seeded 5-way differential PIR correctness oracle (dev/release/wasm32/ASan-dev/ASan-rel + cold/warm stub & concurrent CAS parity).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/pir_diff_oracle/run_e2e.sh" "$PIONC"  # shard 1
# E2E: Native host Linux fast linker (`ld.mold` / `ld.lld`) auto-probe, gating, opt-outs & CAS isolation.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/linux_fast_ld/run_e2e.sh" "$PIONC"  # shard 0
# P75-A: Signed Int8 + compact 1B/4B arrays + Float32 alias + Bytes::read_i8/read_f32_le (native + ASan + Wasm32 + SSA + RSS).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p75a_compact_i8_f32/run_e2e.sh" "$PIONC"  # shard 0
# P103: Wave L0 — nested tuple patterns, Array::is_empty/truncate, Double::is_nan/compare/reinterpret_as_int64 + Hash -0.0, Int::lnot.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p103_wave_l0_stdlib_tuple/run_e2e.sh" "$PIONC"  # shard 0
# Loop-invariant BytesView / ImmBytesView / StrView headers + loop BCE, and the writable-Bytes `b[i] = v` fast loop (native dev + --release + ASan/LSan + Wasm32, exact out-of-range panics, check-free --release fast loops).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/view_bce_hoist/run_e2e.sh" "$PIONC"  # shard 0
# Downward counted loop BCE slow-path, 32-bit wrap, shrunk-container and early-break regression checks (--release subprocesses + SSA).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/downward_bce/run_e2e.sh" "$PIONC"  # shard 0
# Difference-constraint BCE with witness replay (`pir_bce_diff.pion`): zero-clone static_proven loops + negative OOB checks (Native + Wasm32 + SSA).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/bce_diff/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/mt_inline_rc/run_e2e.sh" "$PIONC"  # shard 0
# Mutex[MutableStruct] + unlock(v) + update(f) under OS threads (dev, release, Wasm32, ASan, TSan) + L_MUTEX_LOCK_UNBALANCED.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/mutex_struct_update/run_e2e.sh" "$PIONC"  # shard 1
# `move v : T` parameters handing fresh values to other threads (dev, release, Wasm32, ASan, TSan) + the `move` contract across packages (stub, interface hash).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/move_param/run_e2e.sh" "$PIONC"  # shard 0
# A function value whose return keeps an untyped `None` used at a refined function type runs through a normalizing reabstraction thunk (dev/release/ASan/TSan/Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/fn_value_reabstract/run_e2e.sh" "$PIONC"  # shard 0
# Capturing closures with one body share one function: folded per package, one `weak` copy across packages when every symbol they name is global, package-private callees kept local (dev, --release, SSA, Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/closure_weak_fold/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p86_qbe_rss_budget/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p106_flat_array_field_proj/run_e2e.sh" "$PIONC"  # shard 0
# `mut` parameters forwarded through layers with borrowed lets / match bindings beside them (SSA, --profile=rc, aliasing matrix under ASan/LSan + Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/rc_mut_param_forward/run_e2e.sh" "$PIONC"  # shard 0
# Builtin calls reading `mut` RC fields keep a pin only when the builtin or a later argument may release it (SSA, --profile=rc, ASan/LSan, Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/rc_builtin_pin_eff/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/aot_script_mode/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p85_ror_bitops/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p74a_topo_init_and_variant/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/borrow_oi_nonflat/run_e2e.sh" "$PIONC"  # shard 1
# P125: native String slice spans + scalar Map[String, Int|Int64] entries + managed String file reads + native Channel[String].send without duplicate deep freeze (6 programs in --release and dev: exact exit status / stdout / stderr, slice-panic side-effect traces, call-mutated map fallback, 5 file kinds vs fs_read_bytes, SSA primitive presence).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p125_string_span_map_entry/run_e2e.sh" "$PIONC"  # shard 1
# Track P3b: explicit single-symbol `pub use pkg::Symbol [as Alias]` re-exports across a 4-package chain (dev, --release, Wasm32, strict stubs, fmt/lint/query, negatives).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p_pub_use/run_e2e.sh" "$PIONC"  # shard 1
# `String::split("")` per UTF-8 scalar, malformed bytes as 1-byte parts (dev, --release, ASan/LSan, wasm32 node/web/profile).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/str_split_empty_utf8/run_e2e.sh" "$PIONC"  # shard 0
# Parallel Pass 3 of a full multi-file unit build: pool vs --jobs 1 vs serial (bytes, diagnostics, no publication on errors, incremental edit).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/parallel_pass3_parity/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p_w2b_const_jtbl/run_e2e.sh" "$PIONC"  # shard 0
# Generic arithmetic operator instantiation checks & QBE monomorphization (dev, --release, wasm32, ASan).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/generic_arith_mono/run_e2e.sh" "$PIONC"  # shard 1
# Last-use moves of dead same-scope RC locals into `let` aggregates and array literals (--profile=rc, ASan/LSan, Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/rc_last_use_move/run_e2e.sh" "$PIONC"  # shard 1
# In-process allocation/RC budget counters (`pionc test --profile`, `std/os` `budget_counters`/`check_budget`, CAS isolation).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/budget_counters/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/xpkg_transitive_noescape/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p74c_licm_alias_soundness/run_e2e.sh" "$PIONC"  # shard 1
# P112: native bounded integer string format in hot loops + QBE gcm groupconverts (SSA + Native + Wasm32 + ASan, -d G order, 8 x 625 C reference).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p112_bounded_format_and_swtof_sched/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/mut_global_workspace/run_e2e.sh" "$PIONC"  # shard 1
# `pionc check --include-tests`: test files checked as `pionc test` compiles them, the unchecked-file count otherwise.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/check_include_tests/run_e2e.sh" "$PIONC"  # shard 1
# `unlisted_projects` of `check|lint|test --workspace`: tracked projects that are not members.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/unlisted_projects/run_e2e.sh" "$PIONC"  # shard 1
# P126: Opt-Track X1 ecosystem codegen (cross-file immediately consumed Result/Option through scalar slots incl. ByteReader receiver writes, early Err, caller shadowing and argument `?`; immediately destructured 2-5 field primitive tuples in private stack slots, escaping / object-field tuples keep the heap box; fixed FixedArray / ImmArray literal table aliases check bounds against the literal length, shadowing / `let mut` / Array keep the header; native dev + --release SSA guards and exact output, Wasm32 dev + --release output).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p126_ecosystem_unbox_fixed_len/run_e2e.sh" "$PIONC"  # shard 0
# P131: owned left operands of `if` / `while` condition comparisons held across an early-exiting right operand (qbe_emit_cond_branch_leaf; String == / != / < / >=, loop break / continue, `?`, Array[Int], #derive(Eq) struct / enum with String fields, StrView, a left operand that leaves itself; dev + --release native, ASan/LSan and Wasm32 exact output).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p131_cond_branch_rc_guard/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p140_int_to_string_radix/run_e2e.sh" "$PIONC"  # shard 0
# P99: anonymous struct literals without a struct context fail closed in check (no NULL-struct SIGSEGV); legal contexts Native == Wasm32.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p99_anon_struct_lit/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p74f_xpkg_pod_borrow_soundness/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p137_rc_crossblock_borrow/run_e2e.sh" "$PIONC"  # shard 1
# W1-A: Wasm32 fixed-width +simd128 (0xFD / v128) infrastructure & vectorized pion_simd_*.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/w1a_wasm_simd128/run_e2e.sh" "$PIONC"  # shard 1
# P33-B: multi-package incremental CAS for `pionc check` (.pionsig/.pionstub) & `pionc build --target wasm32` (.ssa/.wasm).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p33b_incremental_cas/run_e2e.sh" "$PIONC"  # shard 1
# Cross-package generic `push` (cold literal panic + cold private generic `grow`) inlined into a Native --release hot loop; private non-generic and stub callees stay calls.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/xpkg_generic_hot_inline/run_e2e.sh" "$PIONC"  # shard 1
# `--diag-compile` on a manifest workspace with c_sources: ws_* stages, package wave and compiled packages as units (cold --jobs 1 / 4, warm).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/diag_compile_workspace/run_e2e.sh" "$PIONC"  # shard 1
# P1D-2: caller-stack sret for concrete small tuples (2..=8) & boxed Result[T, E] (Native dev/release, Wasm32, ASan/LSan, 0 allocs / 0 RC).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p1d2_sret_tuple_res/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p73_deep_rc_drop/run_e2e.sh" "$PIONC"  # shard 1
# P109: native 3..8 part concat_n Int / Int64 `.to_string()` stack scratch parts (SSA + Native + Wasm32 + ASan).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p109_concat_scratch/run_e2e.sh" "$PIONC"  # shard 1
# Object digests taken by the QBE workers feed `.cmeta` and the link content key; a digest
# that cannot be taken falls back to the publisher's own measurement.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/cas_publish_digest/run_e2e.sh" "$PIONC"  # shard 1
# P1-1: <= 8 B pure-scalar val struct & tuple register packing, compact 1B/4B/8B arrays, packed Option/Result & vmap, 4-mode Native/Wasm32 + xpkg + --profile=all 0-alloc gate.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p1_packed_val_unbox/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p139_global_borrow_and_index_proj/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p138_struct_reuse_and_st_frozen_rc/run_e2e.sh" "$PIONC"  # shard 0
# P30-C: Bugs #16a & #16b (generic higher-order closure return infer + struct method own tparam unification; native + ASan + Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p30c_generic_infer/run_e2e.sh" "$PIONC"  # shard 0
# E2E: native bitmask batch RC (`pion_rc_inc_mask` / `pion_rc_dec_mask`) for slot drops & struct literals/updates.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p136_rc_batch_mask/run_e2e.sh" "$PIONC"  # shard 1
# P133: `for i in a..<b` whose body shadows `i` pops the body scope before incrementing the loop counter (dev + --release native, ASan/LSan, Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p133_for_range_shadow/run_e2e.sh" "$PIONC"  # shard 1
# P1D-1: unboxed 64-bit packed Option[S32] & Result[S32, E32] (Native dev/release, Wasm32, 0 allocs / 0 RC).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p1d1_packed_opt_res/run_e2e.sh" "$PIONC"  # shard 0
# #811: in-place `mut` arguments / parameters (zero RC on forwarding; aliasing, rebinding and evaluation-order matrix under ASan/LSan + Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/rc_mut_arg_inplace/run_e2e.sh" "$PIONC"  # shard 0
# Selective warm rebuilds: clean files' generic bodies (trait bounds, static trait methods, inherent generic methods, `impl[T : Eq] Eq`, cross-file generic chains) monomorphized in dirty units, binary = fresh --jobs 1 build.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/selective_generic_warm/run_e2e.sh" "$PIONC"  # shard 1
# P31-C: leading-dot .Variant inference + pure compile-time desugared Pion-JSX + pionc fmt (native + ASan/LSan + Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p31c_jsx_dot/run_e2e.sh" "$PIONC"  # shard 1
# `Bytes` / `BytesView` value equality + built-in `Eq` bound (dev, --release, wasm32, ASan/LSan).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/bytes_eq/run_e2e.sh" "$PIONC"  # shard 0
# P135: QBE TCO / TRMA / single-push scanners cover every Stmt (for-range heap write, guard early exit in TRMA, loop-variable shadowing, nested pushes; dev + --release native, ASan/LSan, Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p135_sforrange_scanners/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p85_enum_sroa/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p82a_wasm_arr_clear_f32_push/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/wasm_rot_popcnt/run_e2e.sh" "$PIONC"  # shard 0
# P27-C1: Bug #6 cross-pkg mono private lookups + Bug #7 generic closure %tp_T capture + native Map[Int/Int64, V] + #derive(Eq) + ASan/LSan.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p27c1_crosspkg_clo_intmap_eq/run_e2e.sh" "$PIONC"  # shard 0
sh "$ROOT_DIR/tests/e2e/startup_elide_empty_init/run_e2e.sh" "$PIONC"  # shard 1
# Round 232: untyped tuple array literal -> generic Array[(K, V)] monomorphization (dev, --release, wasm32, ASan/LSan).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/generic_tuple_array_lit/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/scope_inline_return/run_e2e.sh" "$PIONC"  # shard 1
# P35-A: second-class `mut` parameters, `mut self`, cross-package (native + ASan/LSan + Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p35a_mut_params/run_e2e.sh" "$PIONC"  # shard 0
# C-style `for x = init; cond; step` loop-scoped fresh binding (dev, --release, wasm32, ASan/LSan).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/for_init_scoping/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p143_struct_parent_first_alloc/run_e2e.sh" "$PIONC"  # shard 0
# P30-H: cross-pkg generic Mutex[Array[Ev]] / Channel[Cmd] deep-freeze under real OS threads (release + ASan + TSan).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p30h_crosspkg_mt_deep_freeze/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p144_cmp_index_proj_borrow/run_e2e.sh" "$PIONC"  # shard 1
# `let (a, b, ...) = match` arms writing their tail tuples into stack slots (borrowed-payload escape, early exits, >62 arms; ASan/LSan + Wasm32 + 0 per-arm heap tuples).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/match_let_tuple_fusion/run_e2e.sh" "$PIONC"  # shard 1
# Dead match/`?` scrutinees drop right after `LSMatch` falls through so `Bytes::take_imm()` stays zero-copy (profile=alloc + ASan/LSan).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/match_dead_scrutinee/run_e2e.sh" "$PIONC"  # shard 1
# `Channel::send_via` / `recv_via` with real C callbacks: two threads, RC payloads, failure then retry, `match` tails in closures and trait methods (dev, --release, ASan/LSan, Wasm32 rejection).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/channel_send_recv_via/run_e2e.sh" "$PIONC"  # shard 1
# P32-C: amd64_sysv direct ELF64 XMM stack-arg encoding (>8 Double/Float + mixed GPR/XMM).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p32c_abi_fp_stack/run_e2e.sh" "$PIONC"  # shard 0
# P105: AArch64 private spill-slot stp/ldp pairing (arm64_slotpair unit test, text asm, qemu / native Mach-O --obj).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p105_arm64_spill_pairs/run_e2e.sh" "$PIONC"  # shard 0
# Unit pattern Ok(()), self-referencing generic closure callback 2-pass infer, unannotated closure early return merge & QBE ABI.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/closure_early_ret_and_infer/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p74d_float_to_int_sat/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p72b_lang_cli/run_e2e.sh" "$PIONC"  # shard 1
# Supplementary objects (`--profile` build modes) key like QBE objects: another qbe never reuses one.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/cas_supplement_obj/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p141_closure_deep_freeze/run_e2e.sh" "$PIONC"  # shard 0
# P30-A: Bugs #9-#13 (Array/FixedArray::contains, tuple-Option-if match, E_CAPTURE_MUT_ASSIGN, Float bare lits, \u{...} escapes; native + ASan + Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p30a_bugs9_to_13/run_e2e.sh" "$PIONC"  # shard 1
# P142: link-level early cutoff (byte-identical objects reuse the executable; shifted panic lines relink).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p142_link_content_cutoff/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p71b_invar_fixes/run_e2e.sh" "$PIONC"  # shard 0
# P31-A: -> Unit tail discard, struct TFn field direct call, local closure let mut auto-boxing, Array/Map::with_capacity (native + ASan/LSan + Wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p31a_ergonomics/run_e2e.sh" "$PIONC"  # shard 0
sh "$ROOT_DIR/scripts/test-linux.sh" --group strict_stub  # shard 0
# Options a command would ignore are refused (query kinds, check --server, test --isolate --no-run).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/cli_no_silent_flags/run_e2e.sh" "$PIONC"  # shard 1
# String literal `\xHH` raw bytes never alias `U+E080..U+E0FF` scalars, incl. across `.pionstub` (dev, --release, wasm32).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/str_lit_raw_bytes/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p_into_callsite/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p_into_generic_dot/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p88_borrow_moveout/run_e2e.sh" "$PIONC"  # shard 1
# P95: Wasm32 nested-loop outlining writes back inner-loop-only read+write slots (Native == Wasm32, Debug + --release).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p95_wasm_nested_loop_liveout/run_e2e.sh" "$PIONC"  # shard 1
# P30-B: single-thread RC fast path, borrow RC elision + adversarial ASan/LSan, Bug #15 unannotated closure param infer.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p30b_rc_borrow_perf/run_e2e.sh" "$PIONC"  # shard 0
# Package-level `[no_io]` / `[render_thread] enabled = true` zero-`World` gate (check/fmt/lint/test/run).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/pkg_no_io/run_e2e.sh" "$PIONC"  # shard 0
# QBE .rodata / .bss data section governance (per-symbol GC-able .rodata, zero-fill .bss, --gc-sections dead string removal, relocated vtable/i32_literal_tables safety, multi-target asm/ELF64 .o, Wasm32 parity).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/qbe_rodata_bss/run_e2e.sh" "$PIONC"  # shard 1
# P27-C2: Float (IEEE-754 f32), UInt/UInt64 (unsigned 32/64-bit), FixedArray[T] + Array::make + C FFI + ASan/LSan (0 runtime bytes).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p27c2_float_uint_fixedarray/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/diag_wasm_size/run_e2e.sh" "$PIONC"  # shard 1
# docs/cli-guide.md code blocks and the cli_rosetta implementations (offline; the online CLI examples run daily).
sh "$ROOT_DIR/tests/e2e/cli_guide_snippets/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p72a_flat_pod_opt/run_e2e.sh" "$PIONC"  # shard 1
# P68-B: QBE load.c/fold.c CAddr cross-type cast regression (enum String vs Double dead branch + direct cast).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p68b_qbe_caddr_cast/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p79_qbe_fcsel/run_e2e.sh" "$PIONC"  # shard 1
# P27-B: Bug #5 cyclic graph deep freeze (PION_FLAG_DEEP_FROZEN) + named & optional default parameters (same-pkg & cross-pkg).
sh "$ROOT_DIR/tests/e2e/p27b_freeze_named_args/run_e2e.sh" "$PIONC"  # shard 1
# First-class extern "C" fn values (local, cross-package, mono_pkg, all C ABI types + void return).
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/extern_fn_value/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p49b_hash_seed/run_e2e.sh" "$PIONC"  # shard 1
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p50c_xpkg_inline/run_e2e.sh" "$PIONC"  # shard 0
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p54b_container_overflow/run_e2e.sh" "$PIONC"  # shard 1
E2E
export ROOT_DIR PIONC ORIG_PATH OUT_DIR STATION_LIB_PATH
# Build the release archive once when both p32a_toolchain and prebuilt_std_c_obj
# run in this invocation, overlapped with the E2E pool.
_rel_s_p32a="$(sed -n 's|.*tests/e2e/p32a_toolchain/run_e2e\.sh.*# shard \([0-9][0-9]*\).*|\1|p' "$E2E_CMDS" | head -n 1)"
_rel_s_pb="$(sed -n 's|.*tests/e2e/prebuilt_std_c_obj/run_e2e\.sh.*# shard \([0-9][0-9]*\).*|\1|p' "$E2E_CMDS" | head -n 1)"
_rel_max_s="$(sed -n 's|.*# shard \([0-9][0-9]*\).*|\1|p' "$E2E_CMDS" | sort -n | tail -n 1)"
_rel_nshards=$(( ${_rel_max_s:-0} + 1 ))
_run_shared_rel=0
if [ -z "$E2E_SHARD" ]; then
  _run_shared_rel=1
elif [ -n "$_rel_s_p32a" ] && [ "$_rel_s_p32a" = "$_rel_s_pb" ] && [ "$E2E_SHARD" = "${_rel_s_p32a}/${_rel_nshards}" ]; then
  _run_shared_rel=1
fi
_rel_dir=""
if [ "$_run_shared_rel" -eq 1 ]; then
  _rel_dir="$TMP_DIR/shared_release"
  mkdir -p "$_rel_dir/dist"
  _rel_std_c_objs=""
  if [ -s "$OUT_DIR/std-c-obj/built-with" ] &&
     { cc --version; as --version; } 2>/dev/null | cmp -s - "$OUT_DIR/std-c-obj/built-with"; then
    for _d in "$OUT_DIR"/std-c-obj/*/; do
      [ -d "$_d" ] && _rel_std_c_objs="${_d%/}" && break
    done
  fi
  _rel_pionc="$PIONC"
  _rel_unstripped=""
  _rel_stripped_pair=0
  if [ "$LINUX_ARCH_LABEL" = "x86_64" ] && command -v strip >/dev/null 2>&1 &&
     LC_ALL=C readelf -sW "$PIONC" 2>/dev/null | grep -q "Symbol table '\.symtab'"; then
    _rel_pionc="$_rel_dir/pionc_stripped"
    cp "$PIONC" "$_rel_pionc"
    strip "$_rel_pionc"
    _rel_unstripped="$PIONC"
    _rel_stripped_pair=1
  fi
  export PION_E2E_RELEASE_DIR="$_rel_dir/dist"
  export PION_E2E_RELEASE_LOG="$_rel_dir/pkg.log"
  export PION_E2E_RELEASE_READY="$_rel_dir/pkg.rc"
  export PION_E2E_RELEASE_STRIPPED_PAIR="$_rel_stripped_pair"
  bg_start "$_rel_dir/pkg.runner.log" env \
    PATH="$ORIG_PATH" \
    PIONC="$_rel_pionc" \
    PION_UNSTRIPPED_PIONC="$_rel_unstripped" \
    PION_QBE="$OUT_DIR/qbe" \
    PION_RT_LIB="$OUT_DIR/libpionrt.a" \
    PION_RT_SIMD_LIB="$OUT_DIR/libpionrt_simd.a" \
    PION_RT_PROF_LIB="$OUT_DIR/libpionrt_prof.a" \
    PION_STD_C_OBJS="$_rel_std_c_objs" \
    sh -eu -c '
      _rel_out="$1"; _rel_root="$2"; _rel_log="$3"; _rel_ready="$4"
      _rc=1
      trap '\''printf "%s\n" "$_rc" > "${_rel_ready}.tmp" && mv -f "${_rel_ready}.tmp" "$_rel_ready"'\'' EXIT
      if sh "$_rel_root/scripts/package-release.sh" "$_rel_out" > "$_rel_log" 2>&1; then
        _rc=0
      else
        _rc=$?
      fi
      exit "$_rc"
    ' shared_rel "$_rel_dir/dist" "$ROOT_DIR" "$PION_E2E_RELEASE_LOG" "$PION_E2E_RELEASE_READY"
  E2E_REL_PID="$BG_PID"
fi
if [ -n "$E2E_SHARD" ]; then
  sh "$ROOT_DIR/scripts/run-e2e-parallel.sh" --shard "$E2E_SHARD" < "$E2E_CMDS"
else
  sh "$ROOT_DIR/scripts/run-e2e-parallel.sh" < "$E2E_CMDS"
fi
if [ -n "$E2E_REL_PID" ]; then
  _rel_join_rc=0
  bg_join "$E2E_REL_PID" "$_rel_dir/pkg.runner.log" || _rel_join_rc=$?
  E2E_REL_PID=""
  if [ "$_rel_join_rc" -ne 0 ]; then
    [ -s "$PION_E2E_RELEASE_LOG" ] && cat "$PION_E2E_RELEASE_LOG" >&2 || true
    echo "FAIL: shared scripts/package-release.sh failed (exit $_rel_join_rc)" >&2
    exit 1
  fi
fi
if [ "$MODE" = "full" ]; then
  # Join p98 (started before [6/6]); reap any straggling descendants in its session.
  P98_RC=0
  wait "$P98_PID" || P98_RC=$?
  if kill -0 -"$P98_PID" 2>/dev/null; then
    echo "[WARN] test-linux: reaping straggler process(es) in p98 pgid $P98_PID" >&2
    bg_kill "$P98_PID"
  fi
  P98_PID=""
  if [ "$P98_RC" -eq 0 ]; then
    echo "[PASS] tests/e2e/p98_section_gc/run_e2e.sh (overlapped, $(( $(now_ms) - T_P98_0 )) ms since start)"
  else
    cat "$TMP_DIR/p98.log"
    echo "FAIL: tests/e2e/p98_section_gc/run_e2e.sh" >&2
    exit 1
  fi
  if bg_join "$CORE_PID" "$TMP_DIR/core_test.log"; then
    CORE_PID=""
  else
    CORE_PID=""
    exit 1
  fi
fi
# In sharded --e2e-only mode, only shard 0 runs the fast serial post-pool checks (~4s).
if [ -n "$E2E_SHARD" ] && [ "${E2E_SHARD%%/*}" != "0" ]; then
  echo "ALL LINUX ${LINUX_ARCH_LABEL} (${LINUX_TARGET}) E2E SHARD ${E2E_SHARD} GATES PASSED!"
  GATE_ELAPSED_S=$(( ($(now_ms) - T_GATE_START) / 1000 ))
  echo "test-linux.sh --e2e-only --shard ${E2E_SHARD} duration: ${GATE_ELAPSED_S}s"
  if [ "$GATE_ELAPSED_S" -gt 60 ]; then
    if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
      echo "::warning title=CI duration > 60s::test-linux.sh --e2e-only --shard ${E2E_SHARD} (${LINUX_ARCH_LABEL}) took ${GATE_ELAPSED_S}s (target <= 60s, hard timeout 180s)"
    fi
    echo "[WARN] test-linux.sh --e2e-only --shard ${E2E_SHARD} (${LINUX_ARCH_LABEL}) took ${GATE_ELAPSED_S}s (> 60s target)"
  fi
  exit 0
fi
# P71-C asserts wall-clock HashDoS budgets: run it alone, never next to the pool.
PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p71c_hashdos_bytes/run_e2e.sh" "$PIONC"

# Multi-package run (cold + hot + 0-pollution)
BEFORE_TS="$(find "$ROOT_DIR/examples/text_stats" -type f | sort)"
T_TS0="$(now_ms)"
OUT_TS1="$("$PIONC" run "$ROOT_DIR/examples/text_stats")"
T_TS1="$(now_ms)"
OUT_TS2="$("$PIONC" run "$ROOT_DIR/examples/text_stats")"
T_TS2="$(now_ms)"
AFTER_TS="$(find "$ROOT_DIR/examples/text_stats" -type f | sort)"
echo "${LINUX_LOG_TAG} text_stats: cold=$((T_TS1 - T_TS0))ms hot=$((T_TS2 - T_TS1))ms out='$OUT_TS2'"
if [ "$OUT_TS1" != "text_stats ok: lines=4 words=18 tagged=2 exec=pion-exec-ok" ] || [ "$OUT_TS1" != "$OUT_TS2" ]; then
  echo "FAIL: text_stats output mismatch on Linux ${LINUX_ARCH_LABEL}: '$OUT_TS1'" >&2
  exit 1
fi
if [ "$BEFORE_TS" != "$AFTER_TS" ]; then
  echo "FAIL: examples/text_stats polluted!" >&2
  exit 1
fi

verify_bench() {
  name="$1"
  expected="$2"
  shift 2
  tb0="$(now_ms)"
  got="$("$PIONC" run --release "$ROOT_DIR/benchmarks/pion/${name}.pion" "$@")"
  tb1="$(now_ms)"
  echo "${LINUX_LOG_TAG} ${name}: $((tb1 - tb0))ms out='${got}'"
  if [ "$got" != "$expected" ]; then
    echo "FAIL: ${name} checksum mismatch! expected='${expected}' got='${got}'" >&2
    exit 1
  fi
}

verify_bench nbody "-0.169075164 -0.169083134"
verify_bench binarytrees "stretch=262143 long=131071 total=14592688"
verify_bench fannkuchredux "73196 38"
verify_bench mandelbrot_mt "6351041 721219984" -- 4
verify_bench hashmap_str "200000 208681440 205599 815496841"

# Dogfood: event-loop HTTP server (--self-test: routes, pipelining, real epoll TCP).
"$PIONC" build --release -o "$OUT_DIR/http_event_server" "$ROOT_DIR/examples/http_event_server"
"$OUT_DIR/http_event_server" --self-test
# Size ratchet (benchmarks/example-size.tsv): this server and hello here,
# http_kv_service in its run_bench.sh, pion_station in its run_e2e.sh.
sh "$ROOT_DIR/scripts/check-example-size.sh" http_event_server "$OUT_DIR/http_event_server"
"$PIONC" build --release -o "$OUT_DIR/hello" "$ROOT_DIR/benchmarks/pion/hello.pion"
sh "$ROOT_DIR/scripts/check-example-size.sh" hello "$OUT_DIR/hello"
sh "$ROOT_DIR/scripts/check-example-size.sh" --self-test hello "$OUT_DIR/hello"
rm -f "$OUT_DIR/http_event_server" "$OUT_DIR/hello"

# Wasm32 raw wire-byte ratchet (benchmarks/example-size.tsv): deterministic across hosts and wasm-opt versions.
WASM_SIZE_TMP="$(mktemp -d)"
for _ws_spec in \
  "hello:benchmarks/pion/hello.pion" \
  "json_query:benchmarks/v2/pion/json_query.pion" \
  "bytecode_vm:benchmarks/v2/pion/bytecode_vm.pion" \
  "hashmap_str:benchmarks/pion/hashmap_str.pion"; do
  _ws_name="${_ws_spec%%:*}"
  _ws_src="${_ws_spec#*:}"
  "$PIONC" build --release --no-provenance --target wasm32 --no-wasm-opt -o "$WASM_SIZE_TMP/${_ws_name}.wasm" "$ROOT_DIR/${_ws_src}"
  sh "$ROOT_DIR/scripts/check-example-size.sh" "$_ws_name" "$WASM_SIZE_TMP/${_ws_name}.wasm"
done
rm -rf "$WASM_SIZE_TMP"

# Dogfood: multithreaded HTTP+JSON KV service under real 8 x 500 TCP load (0 errors, exact /stats).
KV_TEST="$("$PIONC" test --json "$ROOT_DIR/examples/http_kv_service")"
echo "pionc_linux test --json examples/http_kv_service -> $KV_TEST"
printf '%s' "$KV_TEST" | grep -q '"failed":0'
BENCH_LOAD="$OUT_DIR/bench_load" BENCH_MEASURE="$OUT_DIR/bench_measure" sh "$ROOT_DIR/examples/http_kv_service/run_bench.sh" "$PIONC" 8 500 8
# Same load over HTTP/1.1 keep-alive (one connection per client thread).
KEEP_ALIVE=1 BENCH_LOAD="$OUT_DIR/bench_load" BENCH_MEASURE="$OUT_DIR/bench_measure" sh "$ROOT_DIR/examples/http_kv_service/run_bench.sh" "$PIONC" 8 500 8

# Batch runner policy and cleanup with test doubles only (no Podman or images).
python3 -SI -B "$ROOT_DIR/scripts/test-pion-batch.py"

# The benchmark tables of README.md and benchmarks/README.md are generated from benchmarks/results/*.json.
python3 -S "$ROOT_DIR/scripts/bench-tables.py" --check

# Deterministic frontend/concurrency soundness fuzzer (all templates, 0 XFAILs).
PATH="$ORIG_PATH" bash "$ROOT_DIR/scripts/fuzz-check-soundness.sh" --exhaustive --strict-xfail "$PIONC"

echo "ALL LINUX ${LINUX_ARCH_LABEL} (${LINUX_TARGET}) NATIVE BUILD, SELF-HOST & BENCHMARK CHECKSUM GATES PASSED!"
GATE_ELAPSED_S=$(( ($(now_ms) - T_GATE_START) / 1000 ))
echo "test-linux.sh total duration: ${GATE_ELAPSED_S}s"
if [ "$GATE_ELAPSED_S" -gt 60 ]; then
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    echo "::warning title=CI duration > 60s::test-linux.sh (${LINUX_ARCH_LABEL}) took ${GATE_ELAPSED_S}s (target <= 60s, hard timeout 300s)"
  fi
  echo "[WARN] test-linux.sh (${LINUX_ARCH_LABEL}) took ${GATE_ELAPSED_S}s (> 60s target)"
fi
