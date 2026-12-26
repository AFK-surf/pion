#!/bin/sh
# Native Windows uses windres and checks the linked PE. The cross-target
# fixture supplies tools that copy the resource bytes through both stages.
set -eu
PIONC=$1
case "$PIONC" in /*|?:/*) ;; *) PIONC="$PWD/$PIONC" ;; esac
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export PION_CACHE_DIR="$work/cas" PION_CAS_TRACE=1
mkdir -p "$work/pkg/src" "$work/pkg/sub" "$work/assets"
cat > "$work/pkg/pion.toml" <<'TOML'
[package]
name = "rc_incremental"
version = "0.1.0"
[link.windows]
rc_sources = ["app.rc"]
TOML
echo 'pub fn main() -> Int { 0 }' > "$work/pkg/src/main.pion"
cat > "$work/pkg/app.rc" <<'RC'
#pragma code_page(65001)
#define MY_RES_TYPE 24
#include <local.h>
// 9 ICON "ignored.ico"
/* #include "ignored.h" */
1 RCDATA "sub/data.bin"
3 MY_RES_TYPE "..\\assets\\other.bin"
1 VERSIONINFO
FILEVERSION 1,0,0,0
BEGIN
  BLOCK "StringFileInfo"
  BEGIN
    BLOCK "040904B0"
    BEGIN
      VALUE "FileVersion", "1.0"
    END
  END
END
RC
echo '#include "sub/a.h"' > "$work/pkg/local.h"
echo '#include "../b.h"' > "$work/pkg/sub/a.h"
echo '#include "../assets/version.h"' > "$work/pkg/b.h"
echo '#define BUILD 1' > "$work/assets/version.h"
printf '%s' parent-first > "$work/assets/other.bin"
if [ "$#" = 2 ]; then
  export PION_TARGET=amd64_win PION_RT_LIB="$2" CC="$work/fake_cc" PION_CC="$work/fake_cc"
  export RC_HEADER="$work/assets/version.h"
  export RC_DATA="$work/pkg/sub/data.bin" RC_PARENT="$work/assets/other.bin"
  cat > "$CC" <<'SH'
#!/bin/sh
out=
input=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift ;;
    *.rc) input=$RC_DATA ;;
    */rc_*.res*) input=$1 ;;
  esac
  shift
done
if [ -n "$out" ]; then
  case "$input" in
    "$RC_DATA") cat "$RC_DATA" "$RC_PARENT" "$RC_HEADER" > "$out" ;;
    "") echo obj > "$out" ;;
    *) cat "$input" > "$out" ;;
  esac
fi
SH
  chmod +x "$CC"
  for tool in windres x86_64-w64-mingw32-windres llvm-rc as; do
    cp "$CC" "$work/$tool"
  done
  export PATH="$work:$PATH"
  mkdir -p "$work/cwd/sub"
  cd "$work/cwd"
fi
build_rc() {
  if [ "$1" != HIT ]; then printf '%s' "$2" > "$work/pkg/$3"; fi
  rm -f "$work/app.exe"
  "$PIONC" build -o "$work/app.exe" "$work/pkg" 2>"$work/log" || { cat "$work/log"; exit 1; }
  grep "^\[cas\] rc=.*app.rc $1" "$work/log" || { cat "$work/log"; exit 1; }
  grep -aFq "$2" "$work/app.exe" || {
    echo "FAIL: $1 did not link $2 from $3" >&2
    cat "$work/log" >&2
    exit 1
  }
}
build_rc MISS resource-alpha sub/data.bin
build_rc HIT resource-alpha sub/data.bin
build_rc MISS resource-bravo sub/data.bin
build_rc MISS parent-other ../assets/other.bin
if [ "$#" = 2 ]; then
  # Only the transitive include changes. A CWD shadow then makes lookup ambiguous.
  build_rc MISS '#define BUILD 2' ../assets/version.h
  echo shadow > sub/data.bin
  build_rc BYPASS resource-bravo sub/data.bin
  rm sub/data.bin
fi
printf '%s\n' '#define PAYLOAD "sub/data.bin"' '1 RCDATA PAYLOAD' > "$work/pkg/app.rc"
build_rc BYPASS resource-delta sub/data.bin
build_rc BYPASS resource-gamma sub/data.bin
echo "[PASS] incremental RC and linked bytes"
