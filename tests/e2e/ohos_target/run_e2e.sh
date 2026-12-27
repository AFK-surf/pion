#!/usr/bin/env sh
# HarmonyOS / OpenHarmony targets (SPEC.md §4.1): the ELF objects, the `ohos` manifest predicates and
# the NDK lookup, with a stand-in NDK whose clang records its arguments. With `$OHOS_NDK_HOME` set the
# shared library is linked for real as well.
set -eu
. "$(dirname -- "$0")/../lib.sh"

ROOT_DIR="$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc_linux}"
if [ ! -x "$PIONC" ] && [ -x "$ROOT_DIR/out/pionc2" ]; then
  PIONC="$ROOT_DIR/out/pionc2"
fi
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
export PION_CACHE_DIR="$T/cas"
REAL_NDK="${OHOS_NDK_HOME:-}"
[ -z "$REAL_NDK" ] || [ -d "$REAL_NDK/llvm" ] || REAL_NDK="$REAL_NDK/native"
unset OHOS_NDK_HOME OHOS_SDK_HOME PION_OHOS_CC PION_OHOS_CXX CC CXX AR PION_TARGET PION_TARGET_LIBC || true

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

APP="$T/app"
mkdir -p "$APP/src" "$APP/csrc"
wf > "$APP/pion.toml" <<'X'
[package]
name = "app"
version = "0.1.0"

[targets]
"src/plat_ohos.pion" = ["ohos"]
"src/plat_linux.pion" = ["linux", "android"]

[link.ohos]
c_sources = ["csrc/plat.c"]
libs = ["hilog_ndk.z"]
X
wf > "$APP/csrc/plat.c" <<'X'
#ifndef __OHOS__
#error not an OpenHarmony compile
#endif
#include <hilog/log.h>
int plat(void) { return OH_LOG_Print(LOG_APP, LOG_INFO, 1, "pion", "hi") < 0 ? 0 : 7; }
X
wf > "$APP/src/plat_ohos.pion" <<'X'
extern "C" fn plat() -> Int

fn plat_id() -> Int {
  unsafe { plat() }
}
X
wf > "$APP/src/plat_linux.pion" <<'X'
fn plat_id() -> Int {
  not_for_ohos
}
X
wf > "$APP/src/lib.pion" <<'X'
let table : Array[String] = ["a", "b", "c"]

pub extern "C" fn app_go(n : Int) -> Int {
  let m : Map[String, Int] = Map([])
  let mut i = 0
  while i < n {
    m.set(i.to_string(), i)
    i = i + 1
  }
  table.length() + m.length() + plat_id()
}
X

# A stand-in NDK: its clang writes down its arguments and copies an object of ours as its output.
FAKE="$T/sdk/native"
mkdir -p "$FAKE/llvm/bin" "$FAKE/sysroot/usr/lib"
wf > "$FAKE/llvm/bin/clang" <<X
#!/bin/sh
printf '%s\n' "\$*" >> "$T/cc.log"
case " \$* " in *" --version "*) echo "OHOS clang version 15.0.4"; exit 0 ;; esac
out=
while [ \$# -gt 0 ]; do
  [ "\$1" != -o ] || out=\$2
  shift
done
case "\$*" in *x86_64-linux-ohos*) o=ohos_x64 ;; *) o=ohos_arm64 ;; esac
[ -z "\$out" ] || cp "$T/\$o.o" "\$out"
X
cp "$FAKE/llvm/bin/clang" "$FAKE/llvm/bin/clang++"
chmod +x "$FAKE/llvm/bin/clang" "$FAKE/llvm/bin/clang++"
# (Linux's own `ar` takes the ELF members; macOS's does not)
[ -z "$REAL_NDK" ] || ln -s "$REAL_NDK/llvm/bin/llvm-ar" "$FAKE/llvm/bin/llvm-ar"

# 1. Objects: ELF64 for the target's machine (e_machine 183 AArch64, 62 x86-64).
mkdir -p "$T/pure/src"
sed '/^\[link/,$d' "$APP/pion.toml" | grep -v plat_ > "$T/pure/pion.toml"
sed 's/plat_id()/7/' "$APP/src/lib.pion" > "$T/pure/src/lib.pion"
machine() {
  python3 -S -c 'import sys; d = open(sys.argv[1], "rb").read(20); assert d[:5] == b"\x7fELF\x02"; print(d[18] | d[19] << 8)' "$1"
}
for c in "ohos_arm64 183" "ohos_x64 62" "aarch64-linux-ohos 183" "x86_64-linux-ohos 62"; do
  set -- $c
  OHOS_NDK_HOME="$FAKE" "$PIONC" build --release --target "$1" --emit-obj "$T/$1.o" "$T/pure"
  [ "$(machine "$T/$1.o")" = "$2" ] || fail "$1: e_machine $(machine "$T/$1.o"), want $2"
done
cmp "$T/ohos_arm64.o" "$T/aarch64-linux-ohos.o" || fail "the triple names another target"
echo "ohos: objects ok"

# 2. No NDK: a clean failure that says where one is looked for.
if "$PIONC" build --release --target ohos_arm64 --emit-cdylib "$T/no.so" "$APP" > "$T/no.log" 2>&1; then
  [ -n "$(ls -d /Applications/DevEco-Studio.app 2> /dev/null)" ] || fail "linked without an NDK"
else
  grep -q "OHOS_NDK_HOME" "$T/no.log" || { cat "$T/no.log" >&2; fail "the error does not name OHOS_NDK_HOME"; }
fi
echo "ohos: no NDK ok"

# 3. The NDK's clang is found, given the target's triple and the manifest's libraries.
if [ "$(uname -s)" = Darwin ] && [ -z "$REAL_NDK" ]; then
  echo "ohos_target: PASS (no OHOS_NDK_HOME: links not checked on macOS)"
  exit 0
fi
# (a second SDK: the compiler named by $PION_OHOS_CC brings its own sysroot)
OTHER="$T/other/native"
mkdir -p "$T/other"
cp -R "$FAKE" "$OTHER"
OTHER_CC="$OTHER/llvm/bin/clang"
for c in "ohos_arm64 aarch64-linux-ohos $FAKE -" "ohos_arm64 aarch64-linux-ohos $T/sdk -" \
  "ohos_x64 x86_64-linux-ohos $FAKE -" "ohos_arm64 aarch64-linux-ohos $FAKE $OTHER_CC"; do
  set -- $c
  root="$FAKE/sysroot"
  lld="-fuse-ld=lld"
  unset PION_OHOS_CC
  if [ "$4" != - ]; then
    export PION_OHOS_CC="$4"
    root="$OTHER/sysroot"
    lld= # (a compiler of the user's own keeps its linker)
  fi
  : > "$T/cc.log"
  rm -rf "$PION_CACHE_DIR"
  OHOS_NDK_HOME="$3" "$PIONC" build --release --target "$1" --emit-cdylib "$T/fake.so" "$APP" > "$T/fake.log" 2>&1 ||
    { cat "$T/fake.log" "$T/cc.log" >&2; fail "build with a stand-in NDK: $c"; }
  LINK="$(grep -e ' -shared ' "$T/cc.log" | tail -1)"
  for want in "-shared" "-Wl,-Bsymbolic" $lld "-lhilog_ndk.z" "--target=$2" "--sysroot=$root"; do
    case " $LINK " in *" $want "*) ;; *) fail "$c: link line without $want: $LINK" ;; esac
  done
  case "$LINK" in *-lpthread*) fail "-lpthread: musl has it in libc: $LINK" ;; esac
  for src in plat.c pion_rt.c; do
    grep -e "$src" "$T/cc.log" | grep -e "--target=$2" | grep -q -e "--sysroot=$root" ||
      { cat "$T/cc.log" >&2; fail "$c: $src not compiled for the target"; }
  done
done
unset PION_OHOS_CC
echo "ohos: NDK lookup and link line ok"

# 4. For real, where there is an NDK.
if [ -n "$REAL_NDK" ]; then
  for t in ohos_arm64 ohos_x64; do
    OHOS_NDK_HOME="$REAL_NDK" "$PIONC" build --release --target "$t" --emit-cdylib "$T/$t.so" "$APP"
    "$REAL_NDK/llvm/bin/llvm-nm" -D "$T/$t.so" | grep -q " T app_go" || fail "$t: app_go is not exported"
  done
  echo "ohos: real link ok"
fi
echo "ohos_target: PASS"
