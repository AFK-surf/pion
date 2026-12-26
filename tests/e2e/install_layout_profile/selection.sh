#!/bin/sh
# Real install, package staging and release gates in a tiny checkout. Stand-ins
# for the compiler, QBE and runtime keep this independent of the host toolchain.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL (install selection): $*" >&2; exit 1; }
unset PIONC PION_QBE PION_RT_LIB PION_PY3
mkdir -p "$work/bin" "$work/src"
cd "$work/src"
mkdir -p scripts runtime out bootstrap vendor/qbe
for f in install package-release build-release build-pionc-release python win-arch toolchain need-built; do
  [ ! -f "$root/scripts/$f.sh" ] || cp "$root/scripts/$f.sh" scripts/
done
for f in runtime/pion_wasm_rt.mjs runtime/pion_wasm_rt_web.mjs runtime/pion_rt.c runtime/pion_math.c runtime/pion_budget_stub.c runtime/pion_rt.h \
    runtime/pion_prof.c runtime/pion_prof.h LICENSE THIRD_PARTY_NOTICES.md vendor/qbe/LICENSE; do
  echo fixture > "$f"
done
echo seed | gzip > bootstrap/pionc-seed.ssa.gz
echo 'printf "#!/bin/sh\nexit 0\n" > "$1"; chmod +x "$1"' > scripts/build-qbe.sh
echo 'echo rt > out/libpionrt.a; echo cli > out/libpionrt_cli.a; echo simd > out/libpionrt_simd.a' > scripts/build-runtime.sh
echo 'echo prof > out/libpionrt_prof.a' > scripts/build-prof-rt.sh
cat > scripts/bootstrap.sh <<'BOOT'
set -eu
ROOT_DIR=$PWD
OUT_DIR=$PWD/out
. scripts/toolchain.sh
cp "$CC" out/pionc2
echo '# current dev' >> out/pionc2
pion_record_build "$(pion_clean_rev)" out/.built-rev out/pionc2 out/qbe
BOOT
# Stop packaging just after the actual compiler copy, before zip/tar.
echo 'if [ -n "${STAGED:-}" ]; then mkdir -p "$2"; cp "$2"/../../../bin/pionc* "$STAGED"; exit 42; fi' > scripts/stage-std.sh
echo 'out/' > .gitignore
git init -q
git add .
commit() { git -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false commit -qam "$1"; }
commit A

real_python=$(command -v python3)
export PATH="$work/bin:$PATH" CC="$work/bin/cc" HOST_OS=MINGW64_NT-10.0 MSYSTEM_CARCH=x86_64
printf '#!/bin/sh\nif [ "$1" = -m ]; then echo x86_64; else echo "$HOST_OS"; fi\n' > "$work/bin/uname"
cat > "$CC" <<'DRIVER'
#!/bin/sh
set -eu
case "$1" in
  doctor) echo '{"ok":true}'; exit "${DOCTOR_RC:-0}" ;;
  --version) exit 0 ;;
esac
while [ "$#" -gt 0 ]; do
  case "$1" in
    --emit-ssa) echo "ssa ${SSA_OF:+$0}" > "$2" ;;
    -o) cp "$0" "$2"; echo '# built' >> "$2" ;;
  esac
  shift
done
DRIVER
chmod +x "$CC" "$work/bin/uname"
# What the installation may not need, since MSYS2 brings none of it.
mkdir "$work/without"
for f in cmp diff; do
  printf '#!/bin/sh\nexit 127\n' > "$work/without/$f"
  chmod +x "$work/without/$f"
done
install() { PATH="$work/without:$PATH" sh scripts/install.sh --prefix "$work/tc" "$@" > "$work/log" || { cat "$work/log"; fail install; }; }
package() {
  rc=0
  STAGED="$work/staged" sh scripts/package-release.sh > "$work/log" || rc=$?
  [ "$rc" = 42 ] && cmp "$1" "$work/staged" || fail "package expected $1"
}

# build-pionc-release.sh reports the size of what it built and never fails on it.
cat > "$work/bin/sized" <<'SIZED'
#!/bin/sh
[ -z "${ARGS_LOG:-}" ] || printf '%s\n' "$@" > "$ARGS_LOG"
[ "$SIZE" != fail ] || exit 7
while [ "$1" != -o ]; do shift; done
dd if=/dev/zero of="$2" bs=1 count=0 seek="$SIZE" 2>/dev/null
SIZED
chmod +x "$work/bin/sized"
# <size> <GITHUB_ACTIONS> <expected stderr>
sized() {
  rm -f "$work/pionc_x"
  SIZE=$1 GITHUB_ACTIONS=$2 sh scripts/build-pionc-release.sh "$work/bin/sized" "$work/pionc_x" > "$work/log" 2> "$work/err" ||
    fail "size report: exit $? at $1 bytes"
  [ ! -s "$work/log" ] && [ "$(cat "$work/err")" = "$3" ] || { cat "$work/log" "$work/err"; fail "size report at $1 bytes"; }
  [ "$(wc -c < "$work/pionc_x" | tr -d ' ')" = "$1" ] || fail "size report changed the output"
}
sized 9437184 true '[size-budget] pionc_x: 9437184 bytes, limit < 10485760, headroom 1048576 bytes (10.0%)'
line='pionc_x: 9698216 bytes, limit < 10485760, headroom 787544 bytes (7.5%)'
sized 9698216 false "[size-budget] $line
[WARN] [size-budget] pionc_x headroom < 1048576 (9698216 / 10485760, headroom=787544)"
sized 9698216 true "[size-budget] $line
[WARN] [size-budget] pionc_x headroom < 1048576 (9698216 / 10485760, headroom=787544)
::warning title=pionc release size::$line"
sized 9437185 '' '[size-budget] pionc_x: 9437185 bytes, limit < 10485760, headroom 1048575 bytes (10.0%)
[WARN] [size-budget] pionc_x headroom < 1048576 (9437185 / 10485760, headroom=1048575)'
sized 10485760 '' '[size-budget] pionc_x: 10485760 bytes, limit < 10485760, headroom 0 bytes (0.0%)
[WARN] [size-budget] pionc_x at or over the limit (10485760 / 10485760, headroom=0)'
line='pionc_x: 11534336 bytes, limit < 10485760, headroom -1048576 bytes (-10.0%)'
sized 11534336 true "[size-budget] $line
[WARN] [size-budget] pionc_x at or over the limit (11534336 / 10485760, headroom=-1048576)
::warning title=pionc release size::$line"
if [ -c /dev/full ]; then # Linux only
  SIZE=9698216 sh scripts/build-pionc-release.sh "$work/bin/sized" "$work/pionc_x" 2>/dev/full || fail 'an unwritable size report failed the build'
fi
rc=0
SIZE=fail sh scripts/build-pionc-release.sh "$work/bin/sized" "$work/pionc_x" 2> "$work/err" || rc=$?
[ "$rc" = 7 ] && [ ! -s "$work/err" ] || fail "failed build: exit $rc"
grep -q '^PIONC_SIZE_LIMIT=10485760$' scripts/build-pionc-release.sh &&
  grep -q '^MAX_PIONC_BYTES = 10 \* 1024 \* 1024$' "$root/scripts/check-invariants.sh" || fail 'the two pionc size limits differ'
ARGS_LOG="$work/sized.args" SIZE=9437184 sh scripts/build-pionc-release.sh "$work/bin/sized" "$work/pionc_x" 2> "$work/err" ||
  fail "strip argv check: exit $?"
grep -qx -- '--release' "$work/sized.args" && grep -qx -- '--strip' "$work/sized.args" ||
  { cat "$work/sized.args" >&2; fail 'build-pionc-release.sh must pass --release and --strip'; }

cp "$CC" out/pionc_win.exe
echo '# stale' >> out/pionc_win.exe
install
cp out/pionc_release.exe "$work/good"
install
cmp "$work/good" "$work/tc/bin/pionc.exe" || fail 'old Windows dev displaced a verified release'
if grep -q 'Bootstrapping' "$work/log"; then fail 'clean release rebuilt'; fi
package "$work/good"
# MSYS2 reports the same uname -m for UCRT64 and CLANGARM64.
MSYSTEM_CARCH=aarch64
rc=0
STAGED="$work/staged" sh scripts/package-release.sh > "$work/log" 2>&1 || rc=$?
[ "$rc" = 1 ] && grep -q 'no suitable pionc' "$work/log" || fail 'x64 release accepted as ARM64'
install
grep -q 'QBE (arm64_win)' "$work/log" || fail 'architecture switch did not rebuild'
install
if grep -q 'Bootstrapping' "$work/log"; then fail 'matching ARM64 release rebuilt'; fi
package "$work/good"
echo '# revision B' >> scripts/bootstrap.sh
commit B
install
grep -q 'Bootstrapping' "$work/log" || fail 'reused release from A at B'
echo replaced > out/qbe.exe
install
if grep -q replaced "$work/tc/bin/qbe.exe"; then fail 'replaced QBE reused'; fi
(PIONC=out/pionc_win.exe install)
cmp out/pionc_win.exe "$work/tc/bin/pionc.exe" || fail PIONC
(PIONC=out/pionc_win.exe package out/pionc_win.exe)
echo '# replaced' >> out/pionc_release.exe
install --no-bootstrap
cmp out/pionc_release.exe "$work/tc/bin/pionc.exe" || fail --no-bootstrap
install
cmp "$work/good" "$work/tc/bin/pionc.exe" || fail 'replaced release reused'
if DOCTOR_RC=1 sh scripts/build-release.sh > "$work/log" 2>&1; then fail 'failed doctor accepted'; fi
[ ! -e out/.release-rev ] || fail 'failed release kept its stamp'
if SSA_OF=binary sh scripts/build-release.sh > "$work/log" 2>&1; then fail 'a release without a fixed point accepted'; fi
grep -q 'emits different SSA' "$work/log" || { cat "$work/log"; fail 'no word of the missing fixed point'; }
echo '# dirty' >> scripts/bootstrap.sh
install
git checkout -- scripts/bootstrap.sh
[ ! -e out/.release-rev ] || fail 'dirty release stamped as clean'

HOST_OS=Linux
cp "$work/good" out/pionc_release
cp "$CC" out/pionc_linux
echo qbe > out/qbe
install
grep -q 'current dev' "$work/tc/bin/pionc" || fail 'stale release displaced new dev'
package out/pionc2
echo '# replaced' >> out/pionc2
install
if grep -q replaced "$work/tc/bin/pionc"; then fail 'replaced dev reused'; fi
rm out/pionc_release out/pionc2 out/.built-rev
(PION_PY3=/missing package out/pionc_linux)
install --no-bootstrap
cmp out/pionc_release "$work/tc/bin/pionc" || fail 'no-bootstrap from dev'
mv .git "$work/git"
mv out "$work/old-out"
mkdir out
HOST_OS=MSYS_NT-10.0
install
cmp "$work/good" "$work/tc/bin/pionc.exe" || fail 'source archive install'

. scripts/python.sh
printf '#!/bin/sh\nexit 0\n' > "$work/bin/python3"
printf '#!/bin/sh\nexec "%s" "$@"\n' "$real_python" > "$work/bin/python"
chmod +x "$work/bin/python3" "$work/bin/python"
pion_python_init
[ "$PION_PY3" = python ] || fail 'empty python3 alias'
cp "$work/bin/python" "$work/python 3"
(
  PION_PY3="../python 3"
  pion_python_init
  cd out
  stamp=$(now_ms)
  case "$stamp" in ''|*[!0-9]*) fail 'relative PION_PY3 after cd' ;; esac
)
if (PION_PY3="$work/bin/python3" pion_python_init 2>/dev/null); then fail 'invalid PION_PY3'; fi
echo 'install selection: OK'
