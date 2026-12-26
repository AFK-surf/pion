# Sourced after scripts/bg-lib.sh: a registry of timed background steps plus
# foreground section marks, for gates with a CI time budget
# (scripts/test-windows.sh). The caller defines TMP_DIR, T_GATE_START (epoch
# ms) and now_ms. Self-test: sh scripts/test-bg-tasks.sh.
#
#   bg_task <id> <label> <cmd...>   start a step; log $TMP_DIR/<id>.log
#   bg_task_low <id> <label> ...    the same at below-normal priority (Windows)
#   bg_task_count                   set BG_TASK_COUNT (no subshell)
#   bg_task_wait_any                wait for any running step (no polling),
#                                   print its log and [BG_TIME], exit 1 on fail
#   bg_task_join <id>               join one step; exit 1 if it failed
#   bg_task_join_all                join every remaining step, in launch order
#   bg_task_running <id>            true while <id> is registered
#   bg_task_pids                    pids of the registered steps (for bg_kill)
#   dump_active_bg_logs             tail of every registered step's log, to stderr
#   seg_mark <label>                `[SEG] <label>: +<t>s (<dt>s)` for the
#                                   foreground section that just ended
#
# A step stays registered (in BG_TASKS and $TMP_DIR/bg_tasks.tsv, which
# scripts/bg-tasks-watchdog.py reads) until its join has returned, so a step
# that hangs is still dumped by the watchdog and killed by the caller's cleanup.
# Every joined step prints
# `[BG_TIME] <label>: start=+<t>s end=+<t>s dur=<s>s joined=+<t>s` (gate-relative).

TAB="$(printf '\t')"
BG_TASKS=""

# MSYS2 sh is Bash. Read its clock in the caller: forking date (and
# command substitutions) while the runner is saturated delays every launch.
gate_clock() {
  _gm=${EPOCHREALTIME:-}
  case "$_gm" in
    *[!0-9.,]*) ;;
    [0-9]*[.,][0-9][0-9][0-9][0-9][0-9][0-9])
      _gm_frac=${_gm#*[.,]}
      GATE_MS=${_gm%[.,]*}${_gm_frac%???}
      return ;;
  esac
  GATE_MS="$(date +%s%N 2>/dev/null || true)"
  case "$GATE_MS" in
    '' | *[!0-9]*) GATE_MS="$(now_ms)" ;;
    *) GATE_MS=$((GATE_MS / 1000000)) ;;
  esac
}
gate_ms() {
  gate_clock
  echo "$GATE_MS"
}
# Seconds since the gate started, one decimal ("12.3").
gate_seconds() {
  _gs=$(($1 - T_GATE_START))
  GATE_S="$((_gs / 1000)).$(((_gs % 1000) / 100))"
}
T_SEG_LAST=""
seg_mark() {
  gate_clock
  _sm_now=$GATE_MS
  [ -n "$T_SEG_LAST" ] || T_SEG_LAST="$T_GATE_START"
  _sm_d=$((_sm_now - T_SEG_LAST))
  gate_seconds "$_sm_now"
  echo "[SEG] $1: +${GATE_S}s ($((_sm_d / 1000)).$(((_sm_d % 1000) / 100))s)"
  T_SEG_LAST="$_sm_now"
}
# bg_start_t <log> <cmd...>: bg_start that records when the step started and
# when its command returned (<log>.t0 / <log>.t1, milliseconds).
bg_start_t() {
  _bt_log="$1"
  shift
  gate_clock
  printf '%s\n' "$GATE_MS" > "$_bt_log.t0"
  bg_start "$_bt_log" sh -c '
    _l="$1"
    shift
    _rc=0
    "$@" || _rc=$?
    _t=""
    _bt_now=${EPOCHREALTIME:-}
    case "$_bt_now" in
      [0-9]*[.,][0-9][0-9][0-9][0-9][0-9][0-9])
        _tf=${_bt_now#*[.,]}
        _t="${_bt_now%[.,]*}${_tf%???}"
        ;;
      *)
        _t="$(date +%s%N 2>/dev/null || true)"
        case "$_t" in
          "" | *[!0-9]*) _t="$(python3 -S -c "import time; print(int(time.time()*1000))" 2>/dev/null || true)" ;;
          *) _t=$((_t / 1000000)) ;;
        esac
        ;;
    esac
    printf "%s\n" "$_t" > "$_l.t1"
    exit "$_rc"
  ' bg_t "$_bt_log" "$@"
}
# bg_time_report <label> <log>: the [BG_TIME] line of a joined step.
bg_time_report() {
  [ -s "$2.t0" ] || return 0
  IFS= read -r _br_t0 < "$2.t0" || return 0
  IFS= read -r _br_t1 2>/dev/null < "$2.t1" || _br_t1=""
  case "$_br_t1" in '' | *[!0-9]*) _br_t1="" ;; esac
  gate_clock
  _br_tj=$GATE_MS
  gate_seconds "$_br_t0"
  _br_start=$GATE_S
  gate_seconds "$_br_tj"
  _br_join=$GATE_S
  if [ -n "$_br_t1" ]; then
    gate_seconds "$_br_t1"
    echo "[BG_TIME] $1: start=+${_br_start}s end=+${GATE_S}s dur=$(((_br_t1 - _br_t0) / 1000))s joined=+${_br_join}s"
  else
    echo "[BG_TIME] $1: start=+${_br_start}s end=? joined=+${_br_join}s"
  fi
}
# bg_finish <label> <pid> <log>: join an unregistered step (bg_start /
# bg_start_t) and exit 1 if it failed.
bg_finish() {
  _bf_rc=0
  bg_join "$2" "$3" || _bf_rc=$?
  bg_time_report "$1" "$3"
  if [ "$_bf_rc" -ne 0 ]; then
    echo "FAIL: $1" >&2
    exit 1
  fi
}

bg_tasks_save() {
  printf '%s' "$BG_TASKS" > "$TMP_DIR/bg_tasks.tsv"
}
bg_task() {
  _bk_id="$1"
  _bk_label="$2"
  shift 2
  case "$_bk_id$_bk_label" in
    *"$TAB"* | *"
"*) echo "FAIL: bg_task id/label must not contain a tab or newline" >&2; exit 1 ;;
  esac
  if bg_task_running "$_bk_id"; then
    echo "FAIL: bg_task $_bk_id is already running" >&2
    exit 1
  fi
  bg_start_t "$TMP_DIR/$_bk_id.log" "$@"
  BG_TASKS="$BG_TASKS$_bk_id$TAB$BG_PID$TAB$_bk_label
"
  bg_tasks_save
}
# For CPU-heavy steps off the critical path (no wall-clock assertions): they
# yield the CPUs to the foreground and fill the idle time behind it.
bg_task_low() {
  PION_BG_PRIORITY=below_normal
  export PION_BG_PRIORITY
  bg_task "$@"
  unset PION_BG_PRIORITY
}
bg_task_running() {
  case "
$BG_TASKS" in *"
$1$TAB"*) return 0 ;; esac
  return 1
}
# bg_tasks_remove <id>: drop <id> from the registry.
bg_tasks_remove() {
  _bm_rest=""
  while IFS="$TAB" read -r _bm_i _bm_p _bm_l; do
    [ -n "$_bm_i" ] || continue
    [ "$_bm_i" = "$1" ] && continue
    _bm_rest="$_bm_rest$_bm_i$TAB$_bm_p$TAB$_bm_l
"
  done <<BMEOF
$BG_TASKS
BMEOF
  BG_TASKS="$_bm_rest"
  bg_tasks_save
}
# No-op for an id that was never started (e.g. a step skipped on this host).
bg_task_join() {
  _bj_pid=""
  _bj_label=""
  while IFS="$TAB" read -r _bj_i _bj_p _bj_l; do
    if [ "$_bj_i" = "$1" ]; then
      _bj_pid="$_bj_p"
      _bj_label="$_bj_l"
      break
    fi
  done <<BJEOF
$BG_TASKS
BJEOF
  [ -n "$_bj_pid" ] || return 0
  # Still registered while waiting: a hanging step stays visible to the
  # watchdog and to the caller's cleanup until its join returns.
  _bj_rc=0
  bg_join "$_bj_pid" "$TMP_DIR/$1.log" || _bj_rc=$?
  bg_tasks_remove "$1"
  bg_time_report "$_bj_label" "$TMP_DIR/$1.log"
  if [ "$_bj_rc" -ne 0 ]; then
    echo "FAIL: $_bj_label" >&2
    exit 1
  fi
}
# bg_task_count: sets BG_TASK_COUNT to the number of registered steps (no subshell).
bg_task_count() {
  BG_TASK_COUNT=0
  while IFS="$TAB" read -r _bc_i _bc_p _bc_l; do
    if [ -n "$_bc_i" ]; then
      BG_TASK_COUNT=$((BG_TASK_COUNT + 1))
    fi
  done <<BCEOF
$BG_TASKS
BCEOF
}
# bg_task_wait_any: wait for any registered step without polling, print its
# log and [BG_TIME], and exit 1 if it failed. Uses Bash 5.1+ `wait -n -p`
# (preserving exact exit status); falls back to joining the oldest step.
bg_task_wait_any() {
  [ -n "$BG_TASKS" ] || return 0
  case "${BASH_VERSION:-}" in
    5.[1-9]* | [6-9]* | [1-9][0-9]*)
      _wa_pids=""
      while IFS="$TAB" read -r _wa_i _wa_p _wa_l; do
        if [ -n "$_wa_p" ]; then
          _wa_pids="${_wa_pids:+$_wa_pids }$_wa_p"
        fi
      done <<WAEOF
$BG_TASKS
WAEOF
      [ -n "$_wa_pids" ] || return 0
      _wa_pid=""
      _wa_rc=0
      eval 'wait -n -p _wa_pid $_wa_pids || _wa_rc=$?'
      if [ -z "$_wa_pid" ]; then
        echo "FAIL: bg_task_wait_any: wait -n -p returned no PID (rc=$_wa_rc)" >&2
        exit 1
      fi
      _wa_id=""
      _wa_label=""
      while IFS="$TAB" read -r _wa_i _wa_p _wa_l; do
        if [ "$_wa_p" = "$_wa_pid" ]; then
          _wa_id="$_wa_i"
          _wa_label="$_wa_l"
          break
        fi
      done <<WAEOF2
$BG_TASKS
WAEOF2
      if [ -z "$_wa_id" ]; then
        echo "FAIL: bg_task_wait_any: unknown PID $_wa_pid (rc=$_wa_rc)" >&2
        exit 1
      fi
      if [ "${PION_BG_INHERIT_PG:-0}" != "1" ]; then
        case "$_bg_system" in
          MINGW* | MSYS* | CYGWIN*) ;;
          *)
            if kill -0 -"$_wa_pid" 2>/dev/null; then
              echo "[WARN] bg_task_wait_any: reaping straggler process(es) in pgid $_wa_pid" >&2
              bg_kill "$_wa_pid"
            fi
            ;;
        esac
      fi
      cat "$TMP_DIR/$_wa_id.log"
      bg_tasks_remove "$_wa_id"
      bg_time_report "$_wa_label" "$TMP_DIR/$_wa_id.log"
      if [ "$_wa_rc" -ne 0 ]; then
        echo "FAIL: $_wa_label" >&2
        exit 1
      fi
      ;;
    *)
      bg_task_join "${BG_TASKS%%"$TAB"*}"
      ;;
  esac
}
bg_task_join_all() {
  while [ -n "$BG_TASKS" ]; do
    bg_task_join "${BG_TASKS%%"$TAB"*}"
  done
}
bg_task_pids() {
  while IFS="$TAB" read -r _bp_i _bp_p _bp_l; do
    [ -n "$_bp_p" ] && printf '%s ' "$_bp_p"
  done <<BPEOF
$BG_TASKS
BPEOF
}
dump_active_bg_logs() {
  while IFS="$TAB" read -r _bd_i _bd_p _bd_l; do
    [ -n "$_bd_i" ] || continue
    if [ -s "$TMP_DIR/$_bd_i.log" ]; then
      echo "=== [interrupted tail: $_bd_l] ===" >&2
      tail -n 40 "$TMP_DIR/$_bd_i.log" >&2 || true
    fi
  done <<BDEOF
$BG_TASKS
BDEOF
}
