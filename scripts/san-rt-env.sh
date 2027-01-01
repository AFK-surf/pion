# Sourced by verify-all.sh / test-linux.sh (needs ROOT_DIR and OUT_DIR): builds
# the sanitizer runtimes and ASan+UBSan QBE once and exports
# PION_ASAN_RT_LIB / PION_RT_ASAN_LIB / PION_TSAN_RT_LIB / PION_QBE_SAN_DIR /
# PION_QBE_SAN, with the compiler's name in <artifact>.cc. Where the toolchain
# has no such sanitizer (exit 77) the variable stays unset and the suites skip
# those steps, unless PION_REQUIRE_SANITIZERS=1 (CI): then, like any other
# failure, it fails the gate.
. "$ROOT_DIR/scripts/need-built.sh"
unset PION_ASAN_RT_LIB PION_RT_ASAN_LIB PION_TSAN_RT_LIB PION_QBE_SAN_DIR PION_QBE_SAN
san_rt_unsupported() {
  if [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
    echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ${CC:-cc} cannot link -fsanitize=$1" >&2
    exit 1
  fi
  echo "NOTE: no -fsanitize=$1 toolchain; its steps will be skipped"
}
san_rt_check_asan() {
  case "$1" in
    0)
      need_built "san-rt.sh address" "$OUT_DIR/libpionrt_asan.a"
      printf '%s\n' "${CC:-cc}" > "$OUT_DIR/libpionrt_asan.a.cc"
      export PION_ASAN_RT_LIB="$OUT_DIR/libpionrt_asan.a"
      export PION_RT_ASAN_LIB="$OUT_DIR/libpionrt_asan.a"
      ;;
    77) san_rt_unsupported address ;;
    *) echo "FAIL: ASan runtime build (exit $1)" >&2; exit 1 ;;
  esac
}
san_rt_check_tsan() {
  case "$1" in
    0)
      need_built "san-rt.sh thread" "$OUT_DIR/libpionrt_tsan.a"
      printf '%s\n' "${CC:-cc}" > "$OUT_DIR/libpionrt_tsan.a.cc"
      export PION_TSAN_RT_LIB="$OUT_DIR/libpionrt_tsan.a"
      ;;
    77) san_rt_unsupported thread ;;
    *) echo "FAIL: TSan runtime build (exit $1)" >&2; exit 1 ;;
  esac
}
san_rt_check_qbe() {
  case "$1" in
    0)
      need_built build-qbe-san.sh "$OUT_DIR/qbe-san/qbe"
      export PION_QBE_SAN_DIR="$OUT_DIR/qbe-san"
      export PION_QBE_SAN="$OUT_DIR/qbe-san/qbe"
      ;;
    77) san_rt_unsupported address,undefined ;;
    *) echo "FAIL: ASan+UBSan QBE build (exit $1)" >&2; exit 1 ;;
  esac
}

SAN_RT_JOBS=0
case "${PION_RT_JOBS:-}" in
  ""|*[!0-9]*) ;;
  *)
    _san_j="$PION_RT_JOBS"
    while [ "${_san_j#0}" != "$_san_j" ]; do _san_j="${_san_j#0}"; done
    if [ -n "$_san_j" ] && [ "${#_san_j}" -le 6 ]; then
      SAN_RT_JOBS="$_san_j"
    fi
    ;;
esac

if [ "$SAN_RT_JOBS" -eq 1 ]; then
  SAN_RC=0
  sh "$ROOT_DIR/scripts/san-rt.sh" address "$OUT_DIR/libpionrt_asan.a" || SAN_RC=$?
  san_rt_check_asan "$SAN_RC"
  SAN_RC=0
  sh "$ROOT_DIR/scripts/san-rt.sh" thread "$OUT_DIR/libpionrt_tsan.a" || SAN_RC=$?
  san_rt_check_tsan "$SAN_RC"
  SAN_RC=0
  PION_QBE_SAN_JOBS="${PION_QBE_SAN_JOBS:-1}" sh "$ROOT_DIR/scripts/build-qbe-san.sh" "$OUT_DIR/qbe-san" || SAN_RC=$?
  san_rt_check_qbe "$SAN_RC"
elif [ "$SAN_RT_JOBS" -eq 2 ]; then
  sh "$ROOT_DIR/scripts/san-rt.sh" address "$OUT_DIR/libpionrt_asan.a" &
  SAN_ASAN_PID=$!
  sh "$ROOT_DIR/scripts/san-rt.sh" thread "$OUT_DIR/libpionrt_tsan.a" &
  SAN_TSAN_PID=$!
  SAN_ASAN_RC=0
  wait "$SAN_ASAN_PID" || SAN_ASAN_RC=$?
  SAN_TSAN_RC=0
  wait "$SAN_TSAN_PID" || SAN_TSAN_RC=$?
  san_rt_check_asan "$SAN_ASAN_RC"
  san_rt_check_tsan "$SAN_TSAN_RC"
  SAN_RC=0
  PION_QBE_SAN_JOBS="${PION_QBE_SAN_JOBS:-2}" sh "$ROOT_DIR/scripts/build-qbe-san.sh" "$OUT_DIR/qbe-san" || SAN_RC=$?
  san_rt_check_qbe "$SAN_RC"
else
  sh "$ROOT_DIR/scripts/san-rt.sh" address "$OUT_DIR/libpionrt_asan.a" &
  SAN_ASAN_PID=$!
  sh "$ROOT_DIR/scripts/san-rt.sh" thread "$OUT_DIR/libpionrt_tsan.a" &
  SAN_TSAN_PID=$!
  if [ "$SAN_RT_JOBS" -ge 3 ]; then
    PION_QBE_SAN_JOBS="${PION_QBE_SAN_JOBS:-$((SAN_RT_JOBS - 2))}" sh "$ROOT_DIR/scripts/build-qbe-san.sh" "$OUT_DIR/qbe-san" &
  else
    sh "$ROOT_DIR/scripts/build-qbe-san.sh" "$OUT_DIR/qbe-san" &
  fi
  SAN_QBE_PID=$!
  SAN_ASAN_RC=0
  wait "$SAN_ASAN_PID" || SAN_ASAN_RC=$?
  SAN_TSAN_RC=0
  wait "$SAN_TSAN_PID" || SAN_TSAN_RC=$?
  SAN_QBE_RC=0
  wait "$SAN_QBE_PID" || SAN_QBE_RC=$?
  san_rt_check_asan "$SAN_ASAN_RC"
  san_rt_check_tsan "$SAN_TSAN_RC"
  san_rt_check_qbe "$SAN_QBE_RC"
fi
