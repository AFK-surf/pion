#!/bin/sh
# Join the MSYS2 packages the Windows x86_64 E2E job installs in the background
# (ci.yml, "Install MSYS2 packages in the background"): wait for its exit code
# and fail closed on a non-zero exit, a process gone without an exit code, the
# timeout, or a required tool still missing afterwards.
#
#   sh scripts/ci-join-pacman.sh <dir> [<where>]
#
# <dir> holds pacman.pid (the background process's Windows PID; a POSIX PID
# where there is no tasklist, as in the self-test), pacman.rc (written, by
# rename, once pacman exits) and pacman.log. <where> ends the summary line
# ("background pacman: rc=0, waited 3s <where>").
# PION_PACMAN_JOIN_TIMEOUT_S (default 120) bounds the wait; PION_PACMAN_TOOLS
# (default "gcc openssl") names the commands that must be on PATH after it.
# Self-test: sh scripts/test-bg-tasks.sh.
set -eu

DIR="$1"
WHERE="${2:-in this step}"
TIMEOUT_S="${PION_PACMAN_JOIN_TIMEOUT_S:-120}"
TOOLS="${PION_PACMAN_TOOLS:-gcc openssl}"

fail() {
  echo "FAIL: $*" >&2
  cat "$DIR/pacman.log" >&2 2>/dev/null || true
  exit 1
}
alive() {
  if command -v tasklist >/dev/null 2>&1; then
    MSYS2_ARG_CONV_EXCL='*' tasklist /FI "PID eq $1" /NH /FO CSV | grep -q "\"$1\""
  else
    kill -0 "$1" 2>/dev/null
  fi
}

read_trimmed() {
  _rt_v=""
  IFS= read -r _rt_v < "$1" || true
  _rt_v="${_rt_v%"$(printf '\r')"}"
  while :; do
    case "$_rt_v" in
      " "* | "	"*) _rt_v="${_rt_v#?}" ;;
      *" " | *"	") _rt_v="${_rt_v%?}" ;;
      *) break ;;
    esac
  done
  REPLY="$_rt_v"
}
now_sec() {
  if [ -n "${EPOCHSECONDS:-}" ]; then
    REPLY="$EPOCHSECONDS"
  else
    REPLY="$(date +%s)"
  fi
}

now_sec
T0="$REPLY"
[ -f "$DIR/pacman.pid" ] || fail "background pacman: no $DIR/pacman.pid (never started)"
read_trimmed "$DIR/pacman.pid"
PAC_PID="$REPLY"
# Light polling (a file test every 0.5 s; the process check every 4th round, ~2 s)
# so the wait does not spawn Windows processes against pacman's unpacking.
N=0
while [ ! -f "$DIR/pacman.rc" ]; do
  N=$((N + 1))
  if [ $((N % 4)) = 0 ]; then
    now_sec
    if [ $((REPLY - T0)) -ge "$TIMEOUT_S" ]; then
      fail "background pacman still running after $TIMEOUT_S s"
    fi
    if ! alive "$PAC_PID"; then
      [ -f "$DIR/pacman.rc" ] && break
      fail "background pacman (PID $PAC_PID) exited without an exit code"
    fi
  fi
  sleep 0.5
done
read_trimmed "$DIR/pacman.rc"
PAC_RC="$REPLY"
now_sec
echo "background pacman: rc=$PAC_RC, waited $((REPLY - T0))s $WHERE"
[ "$PAC_RC" = 0 ] || fail "background pacman exited $PAC_RC"
for tool in $TOOLS; do
  command -v "$tool" >/dev/null 2>&1 && continue
  case "$tool" in
    openssl) fail "openssl CLI missing (std/tls e2e would be skipped)" ;;
    *) fail "$tool missing after pacman" ;;
  esac
done
