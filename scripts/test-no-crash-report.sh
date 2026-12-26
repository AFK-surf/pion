#!/bin/sh
# scripts/no-crash-report.c may only skip the crash report (macOS):
# - SIGSEGV, SIGABRT, SIGILL, SIGFPE and SIGTRAP, each in a process, in its child
#   and in a thread, end the same way with and without it;
# - its own status is the command's: exit code or signal;
# - when it cannot be built, started or given a port, the command still runs.
set -eu
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
[ "$(uname -s)" = Darwin ] || { echo "[SKIP] no-crash-report: macOS only"; exit 0; }
CC="${CC:-cc}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
fail() { echo "FAIL: no-crash-report: $*" >&2; exit 1; }
unset PION_NO_CRASH_REPORT
"$CC" -std=gnu11 -O1 -Wall -Wextra -Werror "$ROOT_DIR/scripts/no-crash-report.c" -o "$TMP_DIR/ncr" &
"$CC" -std=gnu11 -O1 -Wall -Wextra -Werror -DPION_TEST_NO_PORT -Wno-unreachable-code -Wno-unused-function -Wno-unused-variable \
  "$ROOT_DIR/scripts/no-crash-report.c" -o "$TMP_DIR/no-port" &
"$CC" -std=gnu11 -O1 -Wall -Wextra -Werror "$ROOT_DIR/scripts/test-no-crash-report.c" -o "$TMP_DIR/crash" &
wait
"$TMP_DIR/crash" plain > "$TMP_DIR/plain" || fail "without it, a crash ended with another signal"
"$TMP_DIR/ncr" "$TMP_DIR/crash" port > "$TMP_DIR/port" || fail "with it, a crash ended with another signal"
[ "$(wc -l < "$TMP_DIR/plain")" -eq 15 ] || fail "$(wc -l < "$TMP_DIR/plain") crashes ran, want 15"
diff "$TMP_DIR/plain" "$TMP_DIR/port" >&2 || fail "a crash ended differently with it"

status() { _rc=0; "$@" > "$TMP_DIR/out" 2> "$TMP_DIR/err" || _rc=$?; }
for cmd in 'exit 0' 'exit 7' 'kill -TERM $$' 'kill -KILL $$'; do
  status sh -c "$cmd"
  want=$_rc
  status "$TMP_DIR/ncr" sh -c "$cmd"
  [ "$_rc" = "$want" ] || fail "'$cmd' ended with $_rc, want $want"
done

status "$TMP_DIR/no-port" sh -c 'echo ran; exit 7'
[ "$_rc" = 7 ] && [ "$(cat "$TMP_DIR/out")" = ran ] && grep -q 'running without it' "$TMP_DIR/err" ||
  fail "without a port the command did not run as usual (exit $_rc)"

# The caller: under it when it works, else a line and the same work.
cat > "$TMP_DIR/caller.sh" <<'SH'
set -eu
[ "${PION_NO_CRASH_REPORT:-}" = 1 ] || { . "$ROOT_DIR/scripts/no-crash-report.sh"; no_crash_report_exec "$OUT" sh "$0"; }
echo "ran ${PION_NO_CRASH_REPORT:-without}"
exit 7
SH
caller() { mkdir -p "$TMP_DIR/$1"; status env ROOT_DIR="$ROOT_DIR" OUT="$TMP_DIR/$1" CC="$2" sh "$TMP_DIR/caller.sh"; }
caller good "$CC"
[ "$_rc" = 7 ] && [ "$(cat "$TMP_DIR/out")" = "ran 1" ] || fail "the caller did not run under it (exit $_rc)"
caller unbuilt false
[ "$_rc" = 7 ] && [ "$(cat "$TMP_DIR/out")" = "ran without" ] && grep -q 'was not built' "$TMP_DIR/err" ||
  fail "the caller stopped when it was not built (exit $_rc)"
mkdir "$TMP_DIR/broken"
printf '#!/bin/sh\nexit 1\n' > "$TMP_DIR/broken/no-crash-report"
chmod +x "$TMP_DIR/broken/no-crash-report"
caller broken "$CC"
[ "$_rc" = 7 ] && [ "$(cat "$TMP_DIR/out")" = "ran without" ] && grep -q 'does not start' "$TMP_DIR/err" ||
  fail "the caller stopped when it did not start (exit $_rc)"
echo "[PASS] no-crash-report: 15 crashes end the same with and without it; the tests run without it when it fails"
