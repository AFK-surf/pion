#!/bin/sh
# Self-test of scripts/bg-tasks.sh (+ bg-lib.sh, scripts/bg-tasks-watchdog.py)
# on the paths a green CI run never takes: a failing step, a step that hangs
# while it is being joined (still visible to the watchdog, dumped and killed
# when the gate is interrupted), the registry bookkeeping, and the arguments a
# step receives.
#
#   sh scripts/test-bg-tasks.sh
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail() {
  echo "FAIL: test-bg-tasks.sh: $*" >&2
  exit 1
}
# Use the same clock in the parent and the three test harnesses (in-process on
# Bash 5+ MSYS2 to avoid hundreds of `date` forks during wait_for polling).
cat > "$WORK/clock.sh" <<'EOF'
_clk_mode=""
case "${EPOCHREALTIME:-}" in
  [0-9]*[.,][0-9][0-9][0-9][0-9][0-9][0-9]) _clk_mode=bash ;;
  *)
    case "$(date +%s%3N 2>/dev/null)" in
      "" | *[!0-9]*) _clk_mode=py ;;
      *) _clk_mode=date ;;
    esac
    ;;
esac
now_ms() {
  case "$_clk_mode" in
    bash)
      _nm=${EPOCHREALTIME}
      _nm_f=${_nm#*[.,]}
      echo "${_nm%[.,]*}${_nm_f%???}"
      ;;
    date) date +%s%3N ;;
    *) python3 -S -c 'import time; print(int(time.time()*1000))' ;;
  esac
}
now_ms_var() {
  case "$_clk_mode" in
    bash)
      _nm=${EPOCHREALTIME}
      _nm_f=${_nm#*[.,]}
      REPLY="${_nm%[.,]*}${_nm_f%???}"
      ;;
    date) REPLY="$(date +%s%3N)" ;;
    *) REPLY="$(python3 -S -c 'import time; print(int(time.time()*1000))')" ;;
  esac
}
EOF
. "$WORK/clock.sh"

# wait_for <seconds> <command...>: poll a condition (a bounded wait for an
# external process, not test synchronisation between our own steps).
wait_for() {
  now_ms_var
  _wf_end=$((REPLY + $1 * 1000))
  shift
  while :; do
    now_ms_var
    [ "$REPLY" -lt "$_wf_end" ] || break
    "$@" && return 0
    sleep 0.25
  done
  return 1
}
alive() {
  kill -0 "$1" 2>/dev/null
}
not_alive() {
  ! kill -0 "$1" 2>/dev/null
}

# The harness every case runs in: the same prelude as scripts/test-windows.sh.
cat > "$WORK/prelude.sh" <<'EOF'
. "$WORK/clock.sh"
T_GATE_START="$(now_ms)"
. "$ROOT_DIR/scripts/bg-lib.sh"
. "$ROOT_DIR/scripts/bg-tasks.sh"
cleanup() {
  _ec=$?
  if [ "$_ec" -ne 0 ]; then
    dump_active_bg_logs
  fi
  # shellcheck disable=SC2046
  bg_kill $(bg_task_pids)
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
EOF

# 1. Registry bookkeeping, join of one step, join of the rest, unknown id.
mkdir -p "$WORK/t1"
cat > "$WORK/t1.sh" <<'EOF'
set -eu
. "$WORK/prelude.sh"
bg_task a "step a" sh -c 'echo A-OUT'
bg_task b "step b (x)" sh -c 'echo B-OUT'
bg_task_running a || { echo "a not registered" >&2; exit 1; }
bg_task_running b || { echo "b not registered" >&2; exit 1; }
bg_task_running c && { echo "c registered" >&2; exit 1; }
grep -q "^a	" "$TMP_DIR/bg_tasks.tsv" || { echo "a missing from bg_tasks.tsv" >&2; exit 1; }
grep -q "^b	.*	step b (x)\$" "$TMP_DIR/bg_tasks.tsv" || { echo "b missing from bg_tasks.tsv" >&2; exit 1; }
_np=0; for _p in $(bg_task_pids); do _np=$((_np + 1)); done
[ "$_np" -eq 2 ] || { echo "expected 2 pids, got $_np" >&2; exit 1; }
if (bg_task a "dup" true) 2>/dev/null; then echo "duplicate id accepted" >&2; exit 1; fi
bg_task_join b
bg_task_running b && { echo "b still registered after its join" >&2; exit 1; }
grep -q "^b	" "$TMP_DIR/bg_tasks.tsv" && { echo "b still in bg_tasks.tsv" >&2; exit 1; }
bg_task_join nope
bg_task_join_all
[ -z "$BG_TASKS" ] || { echo "registry not empty after join_all" >&2; exit 1; }
[ ! -s "$TMP_DIR/bg_tasks.tsv" ] || { echo "bg_tasks.tsv not empty after join_all" >&2; exit 1; }
seg_mark "t1 done"
echo T1-END
EOF
OUT="$(WORK="$WORK" ROOT_DIR="$ROOT_DIR" TMP_DIR="$WORK/t1" sh "$WORK/t1.sh" 2>&1)" || fail "case 1 failed: $OUT"
for want in "B-OUT" "A-OUT" "[BG_TIME] step b (x): start=+" "[BG_TIME] step a: start=+" "[SEG] t1 done: +" "T1-END"; do
  case "$OUT" in *"$want"*) ;; *) fail "case 1 output lacks '$want': $OUT" ;; esac
done
echo "[PASS] bg-tasks: registry, join one, join all, unknown id, duplicate id"

# 2. A failing step fails the gate with its label and its log.
mkdir -p "$WORK/t2"
cat > "$WORK/t2.sh" <<'EOF'
set -eu
. "$WORK/prelude.sh"
bg_task bad "the failing step" sh -c 'echo BAD-LOG; exit 3'
bg_task good "a good step" sh -c 'echo GOOD-LOG'
bg_task_join_all
echo UNREACHABLE
EOF
RC=0
OUT="$(WORK="$WORK" ROOT_DIR="$ROOT_DIR" TMP_DIR="$WORK/t2" sh "$WORK/t2.sh" 2>&1)" || RC=$?
[ "$RC" -ne 0 ] || fail "case 2: a failing step did not fail the gate: $OUT"
case "$OUT" in *UNREACHABLE*) fail "case 2: the gate went on after a failed step" ;; esac
for want in "BAD-LOG" "FAIL: the failing step" "[BG_TIME] the failing step:"; do
  case "$OUT" in *"$want"*) ;; *) fail "case 2 output lacks '$want': $OUT" ;; esac
done
echo "[PASS] bg-tasks: a failing step fails the gate (rc=$RC) with its label and log"

# 3. A step that hangs while it is joined stays registered: the watchdog dumps
#    its log, and interrupting the gate dumps it again and kills it.
mkdir -p "$WORK/t3"
cat > "$WORK/t3.sh" <<'EOF'
set -eu
. "$WORK/prelude.sh"
bg_task slow "the hanging step" sh -c 'echo $$ > "$1"; echo SLOW-STARTED; exec sleep 120' slow "$TMP_DIR/slow.pid"
bg_task quick "a quick step" sh -c 'echo QUICK'
bg_task_join quick
: > "$TMP_DIR/joining"
bg_task_join slow
echo UNREACHABLE
EOF
WORK="$WORK" ROOT_DIR="$ROOT_DIR" TMP_DIR="$WORK/t3" sh "$WORK/t3.sh" > "$WORK/t3.out" 2> "$WORK/t3.err" &
GATE=$!
has_join_marker() { [ -e "$WORK/t3/joining" ] && [ -s "$WORK/t3/slow.pid" ]; }
wait_for 30 has_join_marker || { kill "$GATE" 2>/dev/null || true; fail "case 3: the gate never reached its join (stderr: $(cat "$WORK/t3.err"))"; }
IFS= read -r SLOW_PID < "$WORK/t3/slow.pid" || true
SLOW_PID="${SLOW_PID%"$(printf '\r')"}"
SLOW_PID="${SLOW_PID% }"
alive "$SLOW_PID" || fail "case 3: the hanging step is not running"
grep -q "^slow	.*	the hanging step\$" "$WORK/t3/bg_tasks.tsv" || fail "case 3: the step being joined is missing from bg_tasks.tsv: $(cat "$WORK/t3/bg_tasks.tsv")"
grep -q "^quick	" "$WORK/t3/bg_tasks.tsv" && fail "case 3: a joined step is still in bg_tasks.tsv"
WD_DIR="$WORK/t3"
if command -v cygpath >/dev/null 2>&1; then WD_DIR="$(cygpath -w "$WD_DIR")"; fi
WD_ERR="$(python3 -S "$ROOT_DIR/scripts/bg-tasks-watchdog.py" "$(($(date +%s) - 1))" "$WD_DIR" 0 2>&1 >/dev/null)"
case "$WD_ERR" in
  *"[watchdog tail: the hanging step]"*SLOW-STARTED*) ;;
  *) fail "case 3: the watchdog did not dump the step being joined: $WD_ERR" ;;
esac
case "$WD_ERR" in *"a quick step"*) fail "case 3: the watchdog dumped a joined step" ;; esac
kill -TERM "$GATE"
RC=0
wait "$GATE" || RC=$?
[ "$RC" -ne 0 ] || fail "case 3: the interrupted gate exited 0"
grep -q UNREACHABLE "$WORK/t3.out" && fail "case 3: the interrupted join returned"
grep -q "interrupted tail: the hanging step" "$WORK/t3.err" || fail "case 3: cleanup did not dump the step being joined: $(cat "$WORK/t3.err")"
wait_for 10 not_alive "$SLOW_PID" || fail "case 3: cleanup left the hanging step running (pid $SLOW_PID)"
echo "[PASS] bg-tasks: a hanging step stays registered while joined (watchdog dump), is dumped and killed when the gate is interrupted (rc=$RC)"

# 4. scripts/ci-join-pacman.sh (the Windows E2E job's join of its background
#    pacman) fails closed: a non-zero exit code, a process gone without one, the
#    timeout, no PID file, a required tool missing; passes on rc=0 with the tools.
#    The cases run side by side (each polls for ~2 s at most).
# Its PID file holds a Windows PID where tasklist exists (MSYS2), else a POSIX one.
winpid() {
  if [ -r "/proc/$1/winpid" ]; then cat "/proc/$1/winpid"; else echo "$1"; fi
}
sleep 60 &
LIVE=$!
JOINS=""
cleanup_joins() {
  for _pair in $JOINS; do
    if [ ! -s "$WORK/pac_${_pair%:*}/rc" ]; then
      kill "${_pair#*:}" 2>/dev/null || true
    fi
  done
  kill "$LIVE" 2>/dev/null || true
  wait || true
  rm -rf "$WORK"
}
trap cleanup_joins EXIT
LIVE_PID="$(winpid "$LIVE")"
if command -v tasklist >/dev/null 2>&1; then
  # Windows can reuse a just-reaped PID. Use an odd sentinel outside the
  # aligned PIDs on Windows runners. Check the filter against a live process
  # too: the one-second timeout fires before ci-join-pacman calls tasklist.
  GONE_PID=9999999
  MSYS2_ARG_CONV_EXCL='*' tasklist /FI "PID eq $LIVE_PID" /NH /FO CSV | grep -q "\"$LIVE_PID\"" ||
    fail "case 4: tasklist did not find live PID $LIVE_PID"
else
  sleep 30 &
  GONE=$!
  GONE_PID="$(winpid "$GONE")"
  kill "$GONE" 2>/dev/null || true
  wait "$GONE" 2>/dev/null || true
fi
# <case> <pid or -> <rc or -> [env...]: a pacman dir for the case, then the join in the background.
join_case() {
  _d="$WORK/pac_$1"
  mkdir -p "$_d"
  echo "LOG-$1" > "$_d/pacman.log"
  [ "$2" = - ] || printf '%s' "$2" > "$_d/pacman.pid"
  [ "$3" = - ] || echo "$3" > "$_d/pacman.rc"
  _c=$1
  shift 3
  (
    _rc=0
    env PION_PACMAN_TOOLS=sh "$@" sh "$ROOT_DIR/scripts/ci-join-pacman.sh" "$_d" "in case $_c" > "$_d/out" 2>&1 &
    _join=$!
    trap 'kill "$_join" 2>/dev/null || true; wait "$_join" || true; exit 143' TERM
    wait "$_join" || _rc=$?
    trap - TERM
    echo "$_rc" > "$_d/rc"
  ) &
  JOINS="$JOINS $_c:$!"
}
join_case ok "$LIVE_PID" 0
join_case nonzero "$LIVE_PID" 1
join_case vanished "$GONE_PID" -
join_case timeout "$LIVE_PID" - PION_PACMAN_JOIN_TIMEOUT_S=1
join_case nopid - -
join_case tool "$LIVE_PID" 0 PION_PACMAN_TOOLS="sh pion-no-such-tool"
wait_join() {
  for _pair in $JOINS; do [ -s "$WORK/pac_${_pair%:*}/rc" ] || return 1; done
}
if ! wait_for 30 wait_join; then
  for _pair in $JOINS; do
    _d="$WORK/pac_${_pair%:*}"
    if [ -s "$_d/rc" ]; then
      echo "case 4: $_d exited $(cat "$_d/rc")" >&2
    else
      echo "case 4: $_d unfinished (pid ${_pair#*:})" >&2
      ls -la "$_d" >&2 || true
      cat "$_d/out" >&2 || true
    fi
  done
  fail "case 4: the joins did not finish in 30 s"
fi
kill "$LIVE" 2>/dev/null || true
wait || true
trap 'rm -rf "$WORK"' EXIT
# <case> <want rc: 0 or nonzero> <text the output must hold>...
check_join() {
  _c=$1
  _want=$2
  shift 2
  _rc=""
  IFS= read -r _rc < "$WORK/pac_$_c/rc" || true
  _rc="${_rc%"$(printf '\r')"}"
  _out="$(cat "$WORK/pac_$_c/out")"
  if [ "$_want" = 0 ]; then
    [ "$_rc" = 0 ] || fail "case 4 ($_c): rc=$_rc, want 0: $_out"
  else
    [ "$_rc" != 0 ] || fail "case 4 ($_c): rc=0, want a failure: $_out"
  fi
  for _w do
    case "$_out" in *"$_w"*) ;; *) fail "case 4 ($_c) output lacks '$_w': $_out" ;; esac
  done
}
check_join ok 0 "background pacman: rc=0, waited " "s in case ok"
check_join nonzero 1 "background pacman: rc=1" "FAIL: background pacman exited 1" "LOG-nonzero"
check_join vanished 1 "FAIL: background pacman (PID $GONE_PID) exited without an exit code" "LOG-vanished"
check_join timeout 1 "FAIL: background pacman still running after 1 s" "LOG-timeout"
check_join nopid 1 "never started" "LOG-nopid"
check_join tool 1 "FAIL: pion-no-such-tool missing after pacman" "LOG-tool"
echo "[PASS] ci-join-pacman: rc=0 joins; non-zero rc, vanished process, timeout, no PID file, missing tool fail closed with the log"

# 4. A step receives the arguments it was given, byte for byte: on Windows they
#    pass through native Python and back into MSYS2.
mkdir -p "$WORK/t4"
cat > "$WORK/argv.sh" <<'EOF'
printf '%s args\n' "$#"
for a do printf '[%s]\n' "$a"; done
EOF
cat > "$WORK/t4.sh" <<'EOF'
set -eu
. "$WORK/prelude.sh"
# No spaces in the first: quoting for spaces and tabs alone hides nothing.
set -- 'std/a
std/b
std/c' '' ' two  spaces ' 'tab	tab' 'say "hi"' "it's" 'C:\\a\b\' '\\srv\share' '\"' \
  '*' '/*' '$HOME `id` $(id)' '@file' '#x' 'a;b&c|d' 'end
' 'é'
sh "$WORK/argv.sh" "$@" > "$TMP_DIR/want"
bg_task argv "the argument step" sh "$WORK/argv.sh" "$@"
bg_task_join argv > /dev/null
grep -v '^\[BG_CPU\]' "$TMP_DIR/argv.log" > "$TMP_DIR/got" || true
# The Windows gate's MSYS2 has no diff.
WANT="$(cat "$TMP_DIR/want"; echo x)" GOT="$(cat "$TMP_DIR/got"; echo x)"
[ "$WANT" = "$GOT" ] || { printf 'given:\n%s\nreceived:\n%s\n' "$WANT" "$GOT"; exit 1; }
EOF
OUT="$(WORK="$WORK" ROOT_DIR="$ROOT_DIR" TMP_DIR="$WORK/t4" sh "$WORK/t4.sh" 2>&1)" ||
  fail "case 4: a step received other arguments than it was given: $OUT"
# Too long for Windows once quoted: refused there, never cut short.
cat > "$WORK/t4long.sh" <<'EOF'
set -eu
. "$WORK/prelude.sh"
LONG="$(printf '%8000s' '' | tr ' ' "'")"
bg_task long "the long argument step" sh -c '[ "${#1}" -eq 8000 ] && echo LONG-WHOLE' long "$LONG"
bg_task_join long
EOF
RC=0
OUT="$(WORK="$WORK" ROOT_DIR="$ROOT_DIR" TMP_DIR="$WORK/t4" sh "$WORK/t4long.sh" 2>&1)" || RC=$?
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) LONG_RC=1 LONG_WANT="at most 32000 on Windows" ;;
  *) LONG_RC=0 LONG_WANT="LONG-WHOLE" ;;
esac
[ "$RC" -eq "$LONG_RC" ] || fail "case 4: long argument: rc=$RC, expected $LONG_RC: $OUT"
case "$OUT" in *"$LONG_WANT"*) ;; *) fail "case 4: long argument: output lacks '$LONG_WANT': $OUT" ;; esac
echo "[PASS] bg-tasks: a step receives its arguments byte for byte, or fails"

# 5. bg_task_count and bg_task_wait_any drain running steps without polling,
#    preserving exit status and registry state.
mkdir -p "$WORK/t5"
cat > "$WORK/t5.sh" <<'EOF'
set -eu
. "$WORK/prelude.sh"
bg_task_count
[ "$BG_TASK_COUNT" -eq 0 ] || { echo "expected count 0, got $BG_TASK_COUNT" >&2; exit 1; }
bg_task s1 "wait-any slow" sh -c 'sleep 1; echo S1-OUT'
bg_task s2 "wait-any fast" sh -c 'echo S2-OUT'
bg_task_count
[ "$BG_TASK_COUNT" -eq 2 ] || { echo "expected count 2, got $BG_TASK_COUNT" >&2; exit 1; }
bg_task_wait_any
bg_task_count
[ "$BG_TASK_COUNT" -eq 1 ] || { echo "expected count 1, got $BG_TASK_COUNT" >&2; exit 1; }
bg_task_wait_any
bg_task_count
[ "$BG_TASK_COUNT" -eq 0 ] || { echo "expected count 0 after drain, got $BG_TASK_COUNT" >&2; exit 1; }
[ ! -s "$TMP_DIR/bg_tasks.tsv" ] || { echo "bg_tasks.tsv not empty after wait_any drain" >&2; exit 1; }
echo T5-OK
EOF
OUT="$(WORK="$WORK" ROOT_DIR="$ROOT_DIR" TMP_DIR="$WORK/t5" sh "$WORK/t5.sh" 2>&1)" || fail "case 5a failed: $OUT"
for want in "S1-OUT" "S2-OUT" "[BG_TIME] wait-any fast:" "[BG_TIME] wait-any slow:" "T5-OK"; do
  case "$OUT" in *"$want"*) ;; *) fail "case 5a output lacks '$want': $OUT" ;; esac
done
mkdir -p "$WORK/t5b"
cat > "$WORK/t5b.sh" <<'EOF'
set -eu
. "$WORK/prelude.sh"
bg_task ok "wait-any ok" sh -c 'sleep 1; echo OK-OUT'
bg_task bad "wait-any bad" sh -c 'echo BAD-WAIT; exit 7'
bg_task_wait_any
bg_task_wait_any
echo UNREACHABLE-5B
EOF
RC=0
OUT="$(WORK="$WORK" ROOT_DIR="$ROOT_DIR" TMP_DIR="$WORK/t5b" sh "$WORK/t5b.sh" 2>&1)" || RC=$?
[ "$RC" -ne 0 ] || fail "case 5b: failing wait_any exited 0: $OUT"
case "$OUT" in *UNREACHABLE-5B*) fail "case 5b: continued after failure" ;; esac
for want in "BAD-WAIT" "FAIL: wait-any bad" "[BG_TIME] wait-any bad:"; do
  case "$OUT" in *"$want"*) ;; *) fail "case 5b output lacks '$want': $OUT" ;; esac
done
echo "[PASS] bg-tasks: bg_task_count and bg_task_wait_any drain steps and fail closed"
