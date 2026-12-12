#!/bin/sh
# A cold Zig build may exit successfully after a SKIPPED link. Keep its partial
# cache restorable, but only a completed build can let a future main push skip.
set -eu
prep_done() {
  [ "$1" = success ] && [ -s "cross-prep/xapp-$2.exe" ] || return 1
  for marker in cross-prep/SKIPPED-*; do
    if [ -e "$marker" ]; then return 1; fi
  done
  return 0
}
e2e_done() {
  [ "$1" = success ] && [ -s zig-e2e.log ] &&
    grep -q '^\[SUMMARY\] ci-cross-zig:' zig-e2e.log && ! grep -q '^SKIPPED:' zig-e2e.log
}
state=part
case "$1" in
  x64-prep) if prep_done "$2" amd64_win; then state=full; fi ;;
  x64-e2e) if e2e_done "$2"; then state=full; fi ;;
  # ARM64 prep and E2E populate the same cache.
  arm64-prep) if prep_done "$2" arm64_win && e2e_done "$3"; then state=full; fi ;;
  *) exit 1 ;;
esac
cache="$HOME/.cache/pion-ci-zig-libs"
if [ ! -d "$cache" ] || [ -z "$(ls "$cache")" ]; then state=part; fi
digest=$(ls "$cache" 2>/dev/null | LC_ALL=C sort | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:16])')
echo "d=$state-$digest" >> "$GITHUB_OUTPUT"
