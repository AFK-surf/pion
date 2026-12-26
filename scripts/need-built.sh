# Sourced by scripts that use a build script's outputs right after it returned.
# need_built <script> <file>...: fail when <script> exited 0 without writing a
# <file>. A shell that dies midway can still report 0 (seen under MSYS2 on Windows
# ARM64), and then the first sign was a later step's missing-file error.
need_built() {
  _nb_script=$1
  shift
  for _nb_file in "$@"; do
    [ -s "$_nb_file" ] || { echo "FAIL: $_nb_script exited 0 without producing $_nb_file" >&2; exit 1; }
  done
}
