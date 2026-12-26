# Sourced on macOS. no_crash_report_exec <out dir> <command...>: run <command> in
# this process's place under scripts/no-crash-report.c. If that program cannot be
# built or started, print why and return: the caller goes on without it.
no_crash_report_exec() {
  _ncr_bin="$1/no-crash-report"
  shift
  if [ ! -x "$_ncr_bin" ] || [ "$ROOT_DIR/scripts/no-crash-report.c" -nt "$_ncr_bin" ]; then
    if ! "$CC" -std=gnu11 -O1 -Wall -Wextra -Werror "$ROOT_DIR/scripts/no-crash-report.c" -o "$_ncr_bin.$$" ||
      ! mv -f "$_ncr_bin.$$" "$_ncr_bin"; then
      rm -f "$_ncr_bin.$$"
      echo "[INFO] no-crash-report was not built; the tests run without it" >&2
      return 0
    fi
  fi
  if ! "$_ncr_bin" true; then
    echo "[INFO] no-crash-report does not start; the tests run without it" >&2
    return 0
  fi
  export PION_NO_CRASH_REPORT=1
  exec "$_ncr_bin" "$@"
}
