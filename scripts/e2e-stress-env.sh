# Stress loops of the timing-dependent std e2e suites (sourced, not run).
#
# The rule: stress loops are off by default. A stress loop (the same
# timing-dependent cases repeated N times: signals, PTY / ConPTY sessions,
# console control events, termination handlers, process-group creation) runs
# only when its knob is set explicitly; without it every case runs once, and
# std/proc's 200-child process-group invariant is a regular regression case
# (< 1 s), not a stress loop:
#
#   PION_OS_E2E_STRESS=<rounds>        std/os: signals to the own process
#                                      group, install / reset orders, PTY
#                                      SIGWINCH, Ctrl+Break, EPIPE readers
#   PION_TERM_E2E_PW_REPEAT=<n>        std/term: read_password sessions
#   PION_PROC_E2E_STRESS=<children>    std/proc: child_spawn children that
#                                      must each lead their own process
#                                      group (default 200)
#   PION_PROC_E2E_REPEAT=<rounds>      std/proc: child_wait_event races
#                                      (exit / signal / timeout; default 1)
#   PION_PROC_STRESS=<rounds>          std/proc unit tests: child_communicate
#                                      deadline stress (default 1)
#   PION_THREAD_E2E_STRESS=<rounds>    std/thread: a C host that starts threads
#                                      first thing, detaches them, or returns
#                                      from `main` over running ones (default 1)
#
# CI sets a knob only for a change to that package: its files changed against
# the base (PION_E2E_STRESS_PKGS, from ci.yml's `changes` job: std-os /
# std-term / std-proc / std-thread; pull requests and merge-queue runs alike) or a pull
# request whose branch name names it (GITHUB_HEAD_REF matching *std-os* /
# *std-term* / *std-proc* / *std-thread*). So a flake that the loop shakes out can only turn
# that package's own changes red, and nobody else pays its seconds. A value already in the environment always wins
# (local runs: `PION_OS_E2E_STRESS=300 sh std/os/e2e/run_e2e.sh <pionc>`).
# verify-all.sh, test-linux.sh and test-windows.sh call
# pion_e2e_stress_env before starting their std e2e suites.

pion_e2e_stress_env() {
  _stress_sel=" ${GITHUB_HEAD_REF:-} ${PION_E2E_STRESS_PKGS:-} "
  case "$_stress_sel" in
    *std-os*)
      if [ -z "${PION_OS_E2E_STRESS:-}" ]; then
        case "$(uname -s)" in
          MINGW* | MSYS* | CYGWIN*) PION_OS_E2E_STRESS=50 ;;
          *) PION_OS_E2E_STRESS=150 ;;
        esac
      fi
      ;;
  esac
  case "$_stress_sel" in
    *std-term*) PION_TERM_E2E_PW_REPEAT="${PION_TERM_E2E_PW_REPEAT:-40}" ;;
  esac
  case "$_stress_sel" in
    *std-proc*)
      PION_PROC_E2E_STRESS="${PION_PROC_E2E_STRESS:-2000}"
      # Windows: fewer rounds (every round spawns cmd.exe children), so the
      # Windows job keeps at least 40 s under its 3-minute cap.
      case "$(uname -s)" in
        MINGW* | MSYS* | CYGWIN*)
          PION_PROC_E2E_REPEAT="${PION_PROC_E2E_REPEAT:-10}"
          PION_PROC_STRESS="${PION_PROC_STRESS:-3}"
          ;;
        *)
          PION_PROC_E2E_REPEAT="${PION_PROC_E2E_REPEAT:-40}"
          PION_PROC_STRESS="${PION_PROC_STRESS:-10}"
          ;;
      esac
      ;;
  esac
  case "$_stress_sel" in
    *std-thread*) PION_THREAD_E2E_STRESS="${PION_THREAD_E2E_STRESS:-300}" ;;
  esac
  if [ -n "${PION_THREAD_E2E_STRESS:-}" ]; then
    export PION_THREAD_E2E_STRESS
    echo "e2e stress: PION_THREAD_E2E_STRESS=$PION_THREAD_E2E_STRESS"
  fi
  if [ -n "${PION_OS_E2E_STRESS:-}" ]; then
    export PION_OS_E2E_STRESS
    echo "e2e stress: PION_OS_E2E_STRESS=$PION_OS_E2E_STRESS"
  fi
  if [ -n "${PION_PROC_E2E_STRESS:-}" ]; then
    export PION_PROC_E2E_STRESS
    echo "e2e stress: PION_PROC_E2E_STRESS=$PION_PROC_E2E_STRESS"
  fi
  if [ -n "${PION_PROC_STRESS:-}" ]; then
    export PION_PROC_STRESS
    echo "e2e stress: PION_PROC_STRESS=$PION_PROC_STRESS"
  fi
  if [ -n "${PION_PROC_E2E_REPEAT:-}" ]; then
    export PION_PROC_E2E_REPEAT
    echo "e2e stress: PION_PROC_E2E_REPEAT=$PION_PROC_E2E_REPEAT"
  fi
  if [ -n "${PION_TERM_E2E_PW_REPEAT:-}" ]; then
    export PION_TERM_E2E_PW_REPEAT
    echo "e2e stress: PION_TERM_E2E_PW_REPEAT=$PION_TERM_E2E_PW_REPEAT"
  fi
}
