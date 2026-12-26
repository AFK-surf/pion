# Native Windows Python may write CRLF, which breaks shell arithmetic and
# hex digests. Write these values without a newline, including the probe.
pion_is_python3() {
  _major=$("$1" -c 'import sys; sys.stdout.write(str(sys.version_info[0]))' 2>/dev/null) &&
    [ "$_major" = 3 ]
}

# The Microsoft Store alias can be present without a working interpreter.
# python.org installs sometimes supply only python or the py launcher.
pion_python_init() {
  if [ -n "${PION_PY3:-}" ]; then
    # Release builds and zip packaging change directories after this probe.
    case "$PION_PY3" in
      /*|[A-Za-z]:*) ;;
      */*) PION_PY3="$PWD/$PION_PY3" ;;
    esac
    if pion_is_python3 "$PION_PY3"; then return 0; fi
    echo "FAIL: PION_PY3='$PION_PY3' is not a working Python 3 interpreter" >&2
    return 1
  fi
  for _candidate in python3 python py; do
    if pion_is_python3 "$_candidate"; then
      PION_PY3=$_candidate
      return 0
    fi
  done
  echo "FAIL: no working Python 3 interpreter (tried python3, python, py)" >&2
  return 1
}

now_ms() {
  "$PION_PY3" -c 'import sys, time; sys.stdout.write(str(int(time.time()*1000)))'
}

# Whether two files hold the same bytes. An installation has Python; MSYS2 brings no cmp.
pion_same_file() {
  "$PION_PY3" -c 'import filecmp, sys; sys.exit(not filecmp.cmp(sys.argv[1], sys.argv[2], shallow=False))' "$1" "$2"
}
