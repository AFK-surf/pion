#!/bin/bash
# Draft evidence only: which part of 28a16307 made ASan programs slow on Linux ARM64,
# and whether plain programs are slower too.
set -u
ROOT=$PWD; T=$RUNNER_TEMP/ev; mkdir -p "$T"
echo "pionc: before=$PIONC_BEFORE after=$PIONC_AFTER head=$PIONC_HEAD"
cc --version | head -1; clang --version | head -1; nproc; uname -r; cat /proc/sys/vm/mmap_rnd_bits; cat /sys/kernel/mm/transparent_hugepage/enabled
( sudo apt-get update -qq && sudo apt-get install -y -qq linux-tools-common "linux-tools-$(uname -r)" ) >"$T/apt.log" 2>&1 &
APT=$!
git worktree add -q --detach "$T/w-before" 967fe0eb2e1ea34c38401d0891b60a29c75bc1ba
git worktree add -q --detach "$T/w-after" 28a163077d6bb9cd2d4ee7ce6e5386d04bc5c7b3
git worktree add -q --detach "$T/w-head" e1980599
t() { # label, command...: wall / user / sys
  local n=$1 out; shift
  local s=$EPOCHREALTIME; TIMEFORMAT='%R %U %S'
  out=$( { time timeout 90 "$@" >"$T/out.log" 2>"$T/err.log"; echo "rc=$?"; } 2>&1 ); printf '%-46s wall/user/sys %s\n' "$n" "$(echo $out)"
}
echo "=== 1. plain release programs (user s; same source, 3 rounds interleaved)"
for r in before after head; do
  V=PIONC_${r^^}; P=${!V}; mkdir -p "$T/p-$r"
  PION_CACHE_DIR=$T/cas-$r "$P" build --release -o "$T/p-$r/bench" .evidence/bench.pion || echo "build failed $r"
  for b in binarytrees hashmap_str concat_int; do PION_CACHE_DIR=$T/cas-$r "$P" build --release -o "$T/p-$r/$b" "$T/w-before/benchmarks/pion/$b.pion" || echo "build failed $r $b"; done
done
for i in 1 2 3; do for r in before after head; do echo "--- $r round $i"; "$T/p-$r/bench"; for b in binarytrees hashmap_str concat_int; do t "$b" "$T/p-$r/$b"; done; done; done
wait $APT; PERF=$(ls /usr/lib/linux-tools/*/perf 2>/dev/null | tail -1); echo "perf=$PERF"; tail -2 "$T/apt.log"; sudo sysctl -q kernel.perf_event_paranoid=-1 kernel.kptr_restrict=0

echo "=== 2. ASan programs, runtime variants (program objects built once by each revision's pionc)"
awk '/p77_main.pion"$/{f=1;next} f&&/^EOF$/{exit} f' "$T/w-head/tests/e2e/p77_views_and_lib_os/run_e2e.sh" > "$T/p77.pion"
awk '/native_deep.pion" <<.EOF.$/{f=1;next} f&&/^EOF$/{exit} f' "$T/w-head/tests/e2e/p73_deep_rc_drop/run_e2e.sh" > "$T/p73.pion"
cp "$T/w-head/tests/e2e/p101_map_init_arg_order/p101.pion" "$T/p101.pion"
wc -l "$T"/*.pion
for r in before after head; do V=PIONC_${r^^}; for p in p77 p73 p101; do PION_CACHE_DIR=$T/cas-$r "${!V}" build --release --emit-obj "$T/$p-$r.o" "$T/$p.pion" 2>&1 | head -c 400; done; done
rt() { # out, tree, cc, extra python edit
  local o=$1 src=$2 c=$3 ed=${4:-}; mkdir -p "$T/$o"; cp -r "$src/runtime" "$T/$o/runtime"
  if [ -n "$ed" ]; then python3 .evidence/edit.py "$T/$o/runtime/pion_rt.c" "$ed" || return 1; fi
  for f in pion_rt pion_math pion_budget_stub; do "$c" -std=c11 -O1 -ffp-contract=off -g -fsanitize=address -fno-omit-frame-pointer -w -c "$T/$o/runtime/$f.c" -o "$T/$o/$f.o" || return 1; done
}
build() { # variant, prog object revision, cc
  for p in p77 p73 p101; do "$3" -fsanitize=address "$T/$p-$2.o" "$T/$1"/*.o -lm -lpthread -o "$T/$1/$p" 2>"$T/link.log" || { echo "link failed $1 $p"; tail -3 "$T/link.log"; }; done
}
one() { rt "$1" "$2" "$3" "${5:-}" && build "$1" "$4" "$3" || echo "variant $1 failed"; }
one before "$T/w-before" cc before &
one after "$T/w-after" cc after &
one head "$T/w-head" cc head &
wait
one head-nocharge "$T/w-head" cc head nocharge &
one head-nooffset "$T/w-head" cc head nooffset &
one head-noattr "$T/w-head" cc head noattr &
wait
one after-nocharge "$T/w-after" cc after nocharge &
one head-clang "$T/w-head" clang head &
one before-clang "$T/w-before" clang before &
wait
for v in before after after-nocharge head head-nocharge head-nooffset head-noattr before-clang head-clang; do for p in p101 p73 p77; do
  [ -x "$T/$v/$p" ] || continue; mkdir -p "$T/d"; t "$v $p" "$T/$v/$p" "$T/d"; done; done
echo "=== 3. ASan options on head"
for o in detect_leaks=0 malloc_context_size=0 fast_unwind_on_malloc=0 quarantine_size_mb=1 detect_stack_use_after_return=0; do for v in before head; do for p in p101 p77; do ASAN_OPTIONS=$o t "$v $p $o" "$T/$v/$p" "$T/d"; done; done; done
echo "=== 4. perf"
for v in before head; do for p in p101 p77; do
  echo "--- perf $v $p"; timeout 60 "$PERF" record -o "$T/perf.data" -F 499 -g "$T/$v/$p" "$T/d" >/dev/null 2>&1
  "$PERF" report -i "$T/perf.data" --no-children --stdio -g caller,0.5,callee --percent-limit 4 2>/dev/null | grep -v '^#' | grep -v '^$' | head -45
done; done
echo "=== 5. the suites themselves"
for r in before after head; do V=PIONC_${r^^}; for s in p77_views_and_lib_os p73_deep_rc_drop p131_cond_branch_rc_guard p101_map_init_arg_order; do
  ( cd "$T/w-$r" && t "$r suite $s" sh tests/e2e/$s/run_e2e.sh "${!V}" ); done; done
echo done
