#!/bin/sh
# Self-test of scripts/ci-zig-libcache.py with a fake `zig` (seconds, no Zig
# needed): a cold cache with a tiny time budget stores the entries it can and
# declines the rest (exit 75, `.skipped`), a second run completes it, and a
# fully cached run with an empty Zig cache never makes Zig build a library;
# pull requests (PION_CI_ZIG_MISS=skip) never build one either, and link a
# changed link line from the entry with the same libraries; the final
# link's line is found after Zig's own linker runs, and concurrent stores of
# one key all succeed.
# usage: sh scripts/test-ci-zig-libcache.sh
set -eu
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# Fake Zig: a link "builds" (and counts) its libraries into
# $ZIG_GLOBAL_CACHE_DIR unless they are there, prints an ld.lld line with -v,
# and writes the concatenation of its inputs in link order as the output.
cat > "$TMP/fakezig.py" <<'EOF'
import os, sys, time
a = sys.argv[1:]
gc = os.environ["ZIG_GLOBAL_CACHE_DIR"]
if a == ["version"]:
    print("0.0.0-fake"); sys.exit(0)
assert a[0] in ("cc", "c++"), a
a = a[1:]
if "-Wl,--bogus" in a:
    print("error: unsupported linker arg: --bogus", file=sys.stderr); sys.exit(1)
nostd = "-nostdlib" in a
out = a[a.index("-o") + 1]
target = a[a.index("-target") + 1]
files, lpath, i = [], [], 0
while i < len(a):
    x = a[i]
    if x == "-o" or x == "-target":
        i += 2; continue
    if x.startswith("-L"):
        lpath.append(x[2:])
    elif x.startswith("-l:"):
        files.append(next(os.path.join(d, x[3:]) for d in lpath if os.path.isfile(os.path.join(d, x[3:]))))
    elif not x.startswith("-") and os.path.isfile(x):
        files.append(x)
    i += 1
head, tail = [], []
if not nostd:
    d = os.path.join(gc, "o", "fake-" + target)
    if not os.path.isdir(d):
        time.sleep(float(os.environ.get("FAKE_BUILD_SECONDS", "0")))
        os.makedirs(d, exist_ok=True)  # (concurrent links: case 6)
        for n in ("crt1.o", "libc.a"):
            open(os.path.join(d, n), "w").write("%s %s\n" % (target, n))
        open(os.environ["FAKE_BUILDS"], "a").write(target + "\n")
        # A linker run of Zig's own (as for glibc stubs / crt1.o), printed
        # before the final link's line on a cold cache.
        open(os.path.join(d, "all.map"), "w").write("internal\n")
        if "-v" in a:
            print("ld.lld -shared -o %s %s" % (os.path.join(d, "libc.so"), os.path.join(d, "all.map")), file=sys.stderr)
    head, tail = [os.path.join(d, "crt1.o")], [os.path.join(d, "libc.a")]
race = os.environ.get("FAKE_RACE_DIR")
if race and "-v" in a:
    # Concurrency case: hold each miss link until every racer is on the miss
    # path, so they all store the same key at about the same time.
    open(os.path.join(race, str(os.getpid())), "w").close()
    t0 = time.time()
    while len(os.listdir(race)) < int(os.environ["FAKE_RACERS"]) and time.time() - t0 < 20:
        time.sleep(0.01)
link = head + files + tail
if "-v" in a:
    print("ld.lld -o %s %s" % (out, " ".join(link)), file=sys.stderr)
with open(out, "w") as f:
    for p in link:
        f.write(open(p).read())
EOF
printf '#!/bin/sh\nexec python3 -SI "%s" "$@"\n' "$TMP/fakezig.py" > "$TMP/zig"
chmod +x "$TMP/zig"
printf 'obj\n' > "$TMP/main.o"
export FAKE_BUILDS="$TMP/builds"
: > "$FAKE_BUILDS"
CACHE="$TMP/libcache"
link() {
  # link "<VAR=value ...>" <target> <out>  (env for this call only: function
  # prefix assignments persist in some shells)
  # shellcheck disable=SC2086
  env $1 python3 -SI "$ROOT_DIR/scripts/ci-zig-libcache.py" "$TMP/zig" "$CACHE" cc -target "$2" "$TMP/main.o" -lm -o "$3"
}
builds() { wc -l < "$FAKE_BUILDS" | tr -d ' '; }

# 1. Pull request, cold: declined, nothing built.
export ZIG_GLOBAL_CACHE_DIR="$TMP/zc1"
set +e
link PION_CI_ZIG_MISS=skip t-a "$TMP/a1" 2>"$TMP/err"
rc=$?
set -e
[ "$rc" = 75 ] || fail "PR miss: exit $rc"
grep -q '^SKIPPED: zig cross link (cache miss on a pull request' "$TMP/err" || fail "PR miss message: $(cat "$TMP/err")"
[ "$(builds)" = 0 ] || fail "PR miss built a library"
rm -f "$CACHE/.skipped"

# 2. Main, cold: an entry started within the budget is stored, one started
# past it (PION_CI_ZIG_START_BY already gone) is declined.
link "PION_CI_ZIG_START_BY=$(( $(date +%s) + 3600 ))" t-a "$TMP/a2" 2>"$TMP/err" || fail "first cold link: $(cat "$TMP/err")"
grep -q 'stored .*verified byte-for-byte' "$TMP/err" || fail "first entry not stored: $(cat "$TMP/err")"
set +e
link "PION_CI_ZIG_START_BY=$(( $(date +%s) - 1 ))" t-b "$TMP/b2" 2>"$TMP/err"
rc=$?
set -e
[ "$rc" = 75 ] && grep -q 'past the job.s time budget' "$CACHE/.skipped" || fail "budget miss: exit $rc $(cat "$TMP/err")"
[ "$(ls "$CACHE" | wc -l | tr -d ' ')" = 1 ] || fail "want 1 entry after the budgeted run: $(ls "$CACHE")"
rm -f "$CACHE/.skipped"

# 3. Next run (Zig cache gone, as after actions/cache restore): the first is
# a hit, the second is completed.
export ZIG_GLOBAL_CACHE_DIR="$TMP/zc2"
link "" t-a "$TMP/a3" 2>"$TMP/err" || fail "hit: $(cat "$TMP/err")"
grep -q 'hit ' "$TMP/err" || fail "want a hit: $(cat "$TMP/err")"
link "" t-b "$TMP/b3" 2>"$TMP/err" || fail "second entry: $(cat "$TMP/err")"
grep -q 'stored ' "$TMP/err" || fail "second entry not stored: $(cat "$TMP/err")"
cmp -s "$TMP/a2" "$TMP/a3" || fail "cached link output differs from the normal one"

# 4. All cached, empty Zig cache: no library is built, outputs unchanged.
export ZIG_GLOBAL_CACHE_DIR="$TMP/zc3"
B0="$(builds)"
link PION_CI_ZIG_MISS=skip t-a "$TMP/a4" 2>"$TMP/err" || fail "full hit a: $(cat "$TMP/err")"
link PION_CI_ZIG_MISS=skip t-b "$TMP/b4" 2>"$TMP/err" || fail "full hit b: $(cat "$TMP/err")"
[ "$(builds)" = "$B0" ] || fail "a fully cached run built a library"
cmp -s "$TMP/a2" "$TMP/a4" && cmp -s "$TMP/b3" "$TMP/b4" || fail "cached outputs differ"
[ ! -d "$ZIG_GLOBAL_CACHE_DIR/o" ] || fail "Zig cache written on a full hit"

# 5. Pull request, the link line changed (linker flags only): no exact
# entry, so it links from the entry with the same libraries (not SKIPPED);
# a flag Zig rejects fails the link and marks the step failed; other
# libraries still skip.
export ZIG_GLOBAL_CACHE_DIR="$TMP/zc5"
B0="$(builds)"
link_flags() {
  # link_flags <flag> <target> <out>
  env PION_CI_ZIG_MISS=skip python3 -SI "$ROOT_DIR/scripts/ci-zig-libcache.py" "$TMP/zig" "$CACHE" cc -target "$2" "$TMP/main.o" "$1" -lm -o "$3"
}
link_flags -Wl,--as-needed t-a "$TMP/a5" 2>"$TMP/err" || fail "same-libs link: $(cat "$TMP/err")"
grep -q 'linked from entry .* with the same libraries' "$TMP/err" || fail "want a same-libs link: $(cat "$TMP/err")"
cmp -s "$TMP/a2" "$TMP/a5" || fail "same-libs link output differs"
set +e
link_flags -Wl,--bogus t-a "$TMP/a5b" 2>"$TMP/err"
rc=$?
set -e
[ "$rc" = 1 ] && grep -q 'unsupported linker arg: --bogus' "$TMP/err" || fail "rejected flag: exit $rc $(cat "$TMP/err")"
grep -q 'failed (exit 1) from entry' "$CACHE/.same-libs-failed" || fail "no .same-libs-failed marker"
[ ! -e "$CACHE/.skipped" ] || fail "a same-libs failure wrote .skipped"
set +e
link_flags -Wl,--as-needed t-c "$TMP/c5" 2>"$TMP/err"
rc=$?
set -e
[ "$rc" = 75 ] || fail "other libraries: exit $rc $(cat "$TMP/err")"
[ "$(builds)" = "$B0" ] || fail "a same-libs link built a library"
rm -f "$CACHE/.skipped" "$CACHE/.same-libs-failed"

# 6. Several links store the same key at once (parallel targets): all
# succeed, one entry is kept.
export ZIG_GLOBAL_CACHE_DIR="$TMP/zc4"
CACHE="$TMP/libcache-race"
mkdir -p "$TMP/race"
pids=""
for i in 1 2 3 4; do
  link "FAKE_RACE_DIR=$TMP/race FAKE_RACERS=4" t-r "$TMP/r$i" 2>"$TMP/err-r$i" &
  pids="$pids $!"
done
for p in $pids; do
  wait "$p" || fail "concurrent store failed: $(cat "$TMP"/err-r*)"
done
[ "$(ls "$CACHE" | wc -l | tr -d ' ')" = 1 ] || fail "want 1 entry after concurrent stores: $(ls -a "$CACHE")"
[ "$(grep -l 'stored .*verified' "$TMP"/err-r* | wc -l | tr -d ' ')" = 1 ] || fail "want exactly one store: $(cat "$TMP"/err-r*)"
for i in 2 3 4; do cmp -s "$TMP/r1" "$TMP/r$i" || fail "concurrent outputs differ"; done

# 7. scripts/ci-cross-zig.sh at PION_CI_ZIG_DEADLINE (Linux hosts: it skips
# elsewhere): a step still running is killed; after a cold library build in
# the job it is SKIPPED (and leaves no half-made entry), otherwise it fails.
case "$(uname -s):$(uname -m)" in
  Linux:x86_64) ZHOST=amd64_sysv; ZWIN=amd64_win ;;
  Linux:aarch64) ZHOST=arm64; ZWIN=arm64_win ;;
  *) ZHOST="" ;;
esac
if [ -n "$ZHOST" ]; then
  cat > "$TMP/fakepionc" <<'EOF2'
#!/bin/sh
# Fake pionc build: a cold library build (FAKE_COLD=1) or a slow warm one,
# both longer than the deadline.
[ "${FAKE_COLD:-0}" = 1 ] && echo "k cold" >> "$PION_CI_ZIG_COLD_MARK"
mkdir -p "$PION_CI_ZIG_LIBCACHE/.new-half"
sleep 30
EOF2
  chmod +x "$TMP/fakepionc"
  deadline_run() {
    # deadline_run <cold 0|1> <dir>
    mkdir -p "$2/zig-$ZHOST-0.17.1-v2/ziglang"
    cp "$TMP/zig" "$2/zig-$ZHOST-0.17.1-v2/ziglang/zig"
    env FAKE_COLD="$1" PION_CI_ZIG_DIR="$2" PION_CI_ZIG_LIBCACHE="$2-libs" \
      PION_CI_ZIG_DEADLINE="$(( $(date +%s) + 2 ))" \
      sh "$ROOT_DIR/scripts/ci-cross-zig.sh" --prepare "$2-prep" "$TMP/fakepionc"
  }
  T0="$(date +%s)"
  deadline_run 1 "$TMP/dl1" > "$TMP/out" 2>&1 || fail "cold build at the deadline: $(cat "$TMP/out")"
  grep -q '^SKIPPED: zig cross prep (PION_CI_ZIG_DEADLINE reached after 1 cold' "$TMP/out" || fail "want SKIPPED: $(cat "$TMP/out")"
  [ -f "$TMP/dl1-prep/SKIPPED-$ZWIN" ] || fail "no SKIPPED-$ZWIN marker"
  [ -z "$(ls -A "$TMP/dl1-libs")" ] || fail "half-made entry left: $(ls -A "$TMP/dl1-libs")"
  set +e
  deadline_run 0 "$TMP/dl2" > "$TMP/out" 2>&1
  rc=$?
  set -e
  [ "$rc" = 124 ] && grep -q 'still running at PION_CI_ZIG_DEADLINE without a cold' "$TMP/out" || fail "warm step at the deadline: exit $rc $(cat "$TMP/out")"
  [ ! -e "$TMP/dl2-prep/SKIPPED-$ZWIN" ] || fail "a failed step wrote SKIPPED-$ZWIN"
  [ $(( $(date +%s) - T0 )) -lt 20 ] || fail "the deadline did not stop the steps"

  # One cache miss must leave the other executable intact in either order.
  cat > "$TMP/fakepionc" <<'EOF2'
#!/bin/sh
set -eu
if [ "$4" = "$MISS" ]; then
  echo miss > "$PION_CI_ZIG_LIBCACHE/.skipped"
  exit 1
fi
[ "${FAIL_OTHER:-0}" = 0 ] || exit 3
mkdir -p "$6"
echo exe > "$6/xapp-$4.exe"
EOF2
  for miss in arm64_win amd64_win; do
    other=amd64_win
    [ "$miss" = arm64_win ] || other=arm64_win
    (export MISS="$miss"; deadline_run 0 "$TMP/dl1") || fail "mixed hit/miss: $miss"
    [ -s "$TMP/dl1-prep/SKIPPED-$miss" ] && [ -s "$TMP/dl1-prep/xapp-$other.exe" ] &&
      [ ! -e "$TMP/dl1-prep/SKIPPED-$other" ] && [ ! -e "$TMP/dl1-prep/xapp-$miss.exe" ] || fail "bad artifacts: $miss"
  done
  (export MISS=arm64_win FAIL_OTHER=1; deadline_run 0 "$TMP/dl1") && fail "miss masked a failed x64 link"
fi
# 8. A partial cache remains restorable but cannot suppress the next main build.
(
  cd "$TMP"
  export HOME="$TMP" GITHUB_OUTPUT="$TMP/digest"
  mkdir -p "$HOME/.cache/pion-ci-zig-libs/entry" cross-prep
  digest_case() {
    want=$1
    shift
    : > "$GITHUB_OUTPUT"
    sh "$ROOT_DIR/scripts/ci-zig-cache-digest.sh" "$@"
    grep -Eq "^d=$want-[0-9a-f]{16}$" "$GITHUB_OUTPUT" || fail "$* wanted $want, got $(cat "$GITHUB_OUTPUT")"
  }
  echo exe > cross-prep/xapp-arm64_win.exe
  digest_case part arm64-prep success success
  digest_case part x64-e2e success
  echo '[SUMMARY] ci-cross-zig: host' > zig-e2e.log
  digest_case full x64-e2e success
  digest_case part arm64-prep success success
  echo exe > cross-prep/xapp-amd64_win.exe
  digest_case full arm64-prep success success
  digest_case part arm64-prep failure success
  rm cross-prep/xapp-arm64_win.exe
  digest_case part arm64-prep success success
  echo exe > cross-prep/xapp-arm64_win.exe
  digest_case part arm64-prep success failure
  digest_case part x64-e2e failure
  touch cross-prep/SKIPPED-amd64_win
  digest_case part arm64-prep success success
  rm cross-prep/SKIPPED-amd64_win
  echo 'SKIPPED: link' >> zig-e2e.log
  digest_case part x64-e2e success
  digest_case part arm64-prep success success
)
# Restore chooses the first matching prefix, newest entry first within it.
# Exercise the actual workflow keys so a newer partial cannot mask an older full entry.
python3 -S - "$ROOT_DIR/.github/workflows/ci.yml" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
blocks = re.findall(r"^          restore-keys: \|\n((?:            cross-zig-.+\n)+)", text, re.M)
assert len(blocks) == 2
for block in blocks:
    full, prefix, legacy = (s.strip() for s in block.splitlines())
    assert full == prefix + "full-" and prefix.startswith(legacy)
    newer = prefix + "part-" + "2"*16
    older = prefix + "full-" + "1"*16
    def restore(keys):
        return next(k for p in (full, prefix, legacy) for k in keys if k.startswith(p))
    assert restore([newer, older]) == older
    assert restore([newer]) == newer
    assert restore([legacy + "old"]) == legacy + "old"
    inputs = prefix.split("${{ ", 1)[1].split(" }}", 1)[0]
    # Everything that picks the libraries Zig links: a change to any of them
    # must move the key, or a main push reuses a queue run whose links were SKIPPED.
    for need in ("scripts/ci-zig-libcache.py", "scripts/ci-cross-zig.sh",
                 "compiler/src/cli/cross.pion", "compiler/src/cli/link_line.pion"):
        assert "'%s'" % need in inputs, (need, inputs)
    guard = ("!(startsWith(steps.zigdigest.outputs.d, 'part-') && "
             "startsWith(steps.zigcache.outputs.cache-matched-key, format('%s{0}-full-', %s)))" % (legacy, inputs))
    assert guard in " ".join(text.split()), guard
print("[PASS] Zig restore prefers full caches, guards against partial replacement and keys on every link input")
PY
echo "[PASS] Zig cache keys distinguish complete prep and E2E from partial fills"
echo "[PASS] ci-zig-libcache self-test: PR skip, budgeted partial fill, completion, full hit without builds, same-libs link of a changed link line, internal linker lines, concurrent stores${ZHOST:+, deadline kill (SKIPPED after a cold build, else FAIL)}"
