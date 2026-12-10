#!/bin/sh
# Lists the standard-library packages a gate step runs, derived from the tree:
# every `std/<pkg>/pion.toml` (sorted by name), minus the exclusions below.
# Adding a package to std/ needs no edit to the gate scripts; leaving one out of
# a step needs a row in this table, with the reason.
#
#   sh scripts/std-pkgs.sh <step>     prints one `std/<pkg>` per line
#
# Steps:
#   (every unit-* step lists only packages that have `test` blocks; see has_tests)
#   unit-macos        verify-all.sh std_tests: `pionc test --json`
#   doc-macos         verify-all.sh std_tests: `pionc doc --json`
#   e2e-macos         verify-all.sh E2E list: `std/<pkg>/e2e/run_e2e.sh`
#   unit-linux        test-linux.sh std_tests: `pionc test --json`
#   e2e-linux         test-linux.sh: `std/<pkg>/e2e/run_e2e.sh`
#   unit-windows      test-windows.sh: `pionc test --json`
#   e2e-windows-rest  test-windows.sh: the background job that runs the
#                     `run_e2e.sh` of every package not run elsewhere
#
# Exclusions (step, package, reason):
#   e2e-macos         tls    verify-all.sh places std/tls/e2e/run_e2e.sh and
#                            run_server_e2e.sh at their own spots of the
#                            LPT-ordered E2E list (they are among the slowest)
#   unit-linux        tls    test-linux.sh `tls_client` group (needs the OpenSSL
#                            development files; skipped with a NOTE without them)
#   unit-linux        fetch  test-linux.sh `fetch` group, next to its e2e
#   e2e-linux         tls    test-linux.sh `tls_client` group (as above)
#   e2e-linux         fetch  test-linux.sh `fetch` group (as above)
#   unit-windows      net    std/net polls with kqueue / epoll only; there is no
#                            Windows backend
#   unit-windows      proc   own background job in test-windows.sh: its tests
#                            mostly wait on cmd.exe children, so they run beside
#                            the other packages' instead of after them
#   unit-windows      dial   own background job in test-windows.sh: its tests
#                            mostly wait on the network stack (Windows retries a
#                            refused connect for about 2 s; fallback delays and
#                            deadlines), not on the CPU
#   unit-windows      cmdtest
#                            pure helpers only (no World, no C glue; both path
#                            forms are tested on every platform): run on macOS
#                            and Linux; Windows builds and runs the package end
#                            to end in its e2e (std e2e background job)
#   unit-windows      fetch  pure URL / header / proxy / request-head tests (no
#                            World, no C glue): run on macOS and Linux; Windows
#                            runs the package over loopback in std/fetch e2e
#   e2e-windows-rest  tls    own background job, only when openssl is present
#   e2e-windows-rest  fetch  own background job, only when openssl is present
#   e2e-windows-rest  os proc term
#                            one sequential job (os, then proc, then term) on a
#                            shared CAS: test-windows.sh runs them explicitly
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
STEP="${1:-}"

case "$STEP" in
  unit-macos | doc-macos) EXCLUDE="" ;;
  e2e-macos) EXCLUDE="tls" ;;
  unit-linux | e2e-linux) EXCLUDE="tls fetch" ;;
  unit-windows) EXCLUDE="net proc dial cmdtest fetch" ;;
  e2e-windows-rest) EXCLUDE="tls fetch os proc term" ;;
  *)
    echo "usage: sh scripts/std-pkgs.sh unit-macos|doc-macos|e2e-macos|unit-linux|e2e-linux|unit-windows|e2e-windows-rest" >&2
    exit 2
    ;;
esac

# A package has unit tests when one of its source directories (the package
# root, src/, tests/ — where `pionc test` looks) holds a `*_test.pion` file or
# a `.pion` file with a top-level `test "` block; a package without any is
# left out of the `unit-*` steps by this rule, not by a table row.
has_tests() {
  for _dir in "$1" "$1/src" "$1/tests"; do
    [ -d "$_dir" ] || continue
    for _f in "$_dir"/*.pion; do
      [ -f "$_f" ] || continue
      case "$_f" in *_test.pion) return 0 ;; esac
      grep -q '^test "' "$_f" && return 0
    done
  done
  return 1
}

N=0
for TOML in "$ROOT_DIR"/std/*/pion.toml; do
  [ -f "$TOML" ] || continue
  PKG=$(basename -- "$(dirname -- "$TOML")")
  case " $EXCLUDE " in *" $PKG "*) continue ;; esac
  case "$STEP" in
    e2e-*) [ -f "$ROOT_DIR/std/$PKG/e2e/run_e2e.sh" ] || continue ;;
    unit-*) has_tests "$ROOT_DIR/std/$PKG" || continue ;;
  esac
  echo "std/$PKG"
  N=$((N + 1))
done
# Every step has at least one package today; an empty list means a broken tree.
[ "$N" -gt 0 ] || { echo "FAIL: std-pkgs.sh $STEP: no packages under $ROOT_DIR/std" >&2; exit 1; }
