# Sourced by bootstrap, build-release, install and package-release.
# Match the release and package target selection, before build-release.sh
# supplies a default CC. MSYS2 can change toolchains without changing uname.
_pion_cc=${CC:-}

# A source archive (even inside some other checkout) has no reusable revision.
pion_clean_rev() {
  [ -e "$ROOT_DIR/.git" ] || return 1
  _changes=$(git -C "$ROOT_DIR" status --porcelain --untracked-files=normal -- \
    bootstrap compiler runtime scripts std vendor/qbe 2>/dev/null) || return 1
  [ -z "$_changes" ] && git -C "$ROOT_DIR" rev-parse --verify HEAD 2>/dev/null
}

# The two builds have distinct compilers but share QBE and the runtime. An
# interrupted rebuild of any of these files must invalidate the old proof.
pion_build_id() { # clean revision, compiler, qbe
  [ -n "$1" ] || return 1
  _os=$(uname -s) || return 1
  case "$_os" in
    MINGW*|MSYS*|CYGWIN*|*_NT-*)
      . "$ROOT_DIR/scripts/win-arch.sh"
      _os=Windows
      _arch=$(pion_win_arch "$_pion_cc") || return 1
      ;;
    *) _arch=$(uname -m) || return 1 ;;
  esac
  case "$_arch" in
    aarch64) _arch=arm64 ;;
    amd64) _arch=x86_64 ;;
  esac
  printf '%s\n%s-%s\n' "$1" "$_os" "$_arch"
  # A tree with SIMD kernels also ships libpionrt_simd.a: a missing or rebuilt
  # one invalidates the proof too.
  if [ -f "$ROOT_DIR/runtime/pion_simd.c" ]; then
    git -C "$ROOT_DIR" hash-object --no-filters "$2" "$3" \
      "$OUT_DIR/libpionrt.a" "$OUT_DIR/libpionrt_cli.a" "$OUT_DIR/libpionrt_simd.a" 2>/dev/null
  else
    git -C "$ROOT_DIR" hash-object --no-filters "$2" "$3" \
      "$OUT_DIR/libpionrt.a" "$OUT_DIR/libpionrt_cli.a" 2>/dev/null
  fi
}

pion_record_build() { # starting revision, stamp, compiler, qbe
  if [ -n "$1" ] && [ "$1" = "$(pion_clean_rev)" ] &&
     _id=$(pion_build_id "$1" "$3" "$4"); then
    printf '%s\n' "$_id" > "$2"
  fi
}

pion_matches() { # stamp, compiler
  [ -f "$1" ] && [ -f "$2" ] &&
    _id=$(pion_build_id "$_rev" "$2" "$OUT_DIR/qbe$EXE_EXT") &&
    [ "$_id" = "$(cat "$1")" ]
}

# Only bootstrap.sh's pionc2 has a dev stamp. Keep unstamped local drivers
# available to --no-bootstrap and the traditional dev packaging path.
pion_select() { # install | no-bootstrap | package
  if [ -n "${PIONC:-}" ]; then
    printf '%s\n' "$PIONC"
    return
  fi
  if [ "$1" = no-bootstrap ]; then
    if [ -f "$RELEASE_BIN" ]; then echo "$RELEASE_BIN"; return; fi
  else
    _rev=$(pion_clean_rev) || _rev=
    if pion_matches "$OUT_DIR/.release-rev" "$RELEASE_BIN"; then
      echo "$RELEASE_BIN"
      return
    fi
    if [ -z "$EXE_EXT" ] && pion_matches "$OUT_DIR/.built-rev" "$OUT_DIR/pionc2"; then
      echo "$OUT_DIR/pionc2"
      return
    fi
    # A lone dev build (e.g. test-linux.sh) needs no stamp. With
    # conflicting or stale evidence, require an explicit PIONC.
    [ "$1" = package ] && [ ! -f "$RELEASE_BIN" ] && [ ! -f "$OUT_DIR/.built-rev" ] || return 1
  fi
  case "$UNAME_S" in
    Linux) set -- pionc2 pionc_linux pionc ;;
    Darwin) set -- pionc2 pionc ;;
    *) set -- pionc2.exe pionc_win.exe pionc.exe ;;
  esac
  for _dev do
    if [ -f "$OUT_DIR/$_dev" ]; then echo "$OUT_DIR/$_dev"; return; fi
  done
  return 1
}
