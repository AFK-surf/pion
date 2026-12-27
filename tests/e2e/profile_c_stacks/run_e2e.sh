#!/bin/sh
# End-to-end tests for the C of packages under `--profile` (SPEC.md §4.3):
#   1. `run` and `bench --profile` compile it with frame pointers, whatever the
#      package's own `cc_flags` say: a stack goes on behind a C function that
#      would else have used that register for a value of its own.
#   2. They compile it with `-DPION_PROF=1`, so C that switches stacks can tell
#      the profiler (`pion_prof_stack_switch`, `pion_prof_stack_switched`): what
#      runs on such a stack has all its callers there, down to the C function
#      that began it. What runs on a stack that nobody told of is counted in
#      `incomplete_stacks`, each allocation once.
#   3. These objects have cache keys of their own: a plain build before and after
#      gets the same one, and so does `pionc test --profile`, which records no
#      stacks.
# Usage: sh tests/e2e/profile_c_stacks/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

python3 -SI - "$PIONC" <<'PY'
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

compiler = Path(sys.argv[1]).resolve()

CORO_C = r'''
#include <stddef.h>
#include <stdint.h>

/* The profiled runtime alone has these. */
#ifdef PION_PROF
void pion_prof_stack_switch(const void *lo, const void *hi, const void **old_lo, const void **old_hi);
void pion_prof_stack_switched(void);
#endif

int32_t coro_step(int32_t kind, int32_t n); /* in Pion */

/* coro_call(top, fn, arg): fn(arg) on the stack that ends at top, with a frame pointer of 0. */
void coro_call(void *top, void (*fn)(int32_t), int32_t arg);
#define TEXT_(x) #x
#define TEXT(x) TEXT_(x)
#define CORO_CALL TEXT(__USER_LABEL_PREFIX__) "coro_call"
#if defined(__x86_64__)
__asm__(".text\n.globl " CORO_CALL "\n" CORO_CALL ":\n"
        "pushq %rbp\npushq %rbx\nmovq %rsp, %rbx\nmovq %rdi, %rsp\nmovl %edx, %edi\nxorl %ebp, %ebp\n"
        "callq *%rsi\nmovq %rbx, %rsp\npopq %rbx\npopq %rbp\nretq\n");
#else
__asm__(".text\n.p2align 2\n.globl " CORO_CALL "\n" CORO_CALL ":\n"
        "stp x29, x30, [sp, #-32]!\nstr x19, [sp, #16]\nmov x19, sp\nmov sp, x0\nmov w0, w2\nmov x29, #0\n"
        "blr x1\nmov sp, x19\nldr x19, [sp, #16]\nldp x29, x30, [sp], #32\nret\n");
#endif

static char stack[1 << 16] __attribute__((aligned(16)));
static int32_t tells, result;

static void coro_begin(int32_t n) {
#ifdef PION_PROF
    if (tells) pion_prof_stack_switched();
#endif
    result = coro_step(tells ? 1 : 2, n);
#ifdef PION_PROF
    if (tells) pion_prof_stack_switch(NULL, NULL, NULL, NULL);
#endif
}

/* Runs coro_step on a stack of its own, and tells the profiler of that stack if it is to. */
int32_t coro_run(int32_t tell, int32_t n) {
    tells = tell;
#ifdef PION_PROF
    if (tell) pion_prof_stack_switch(stack, stack + sizeof(stack), NULL, NULL);
#endif
    coro_call(stack + sizeof(stack), coro_begin, n);
#ifdef PION_PROF
    if (tell) pion_prof_stack_switched();
#endif
    return result;
}

/* Keeps more values over the call than x86-64 has registers for, but for the frame pointer. */
int32_t coro_through(int32_t n, const int64_t *v) {
    int64_t a = v[0], b = v[1], c = v[2], d = v[3], e = v[4], f = v[5], g = v[6], h = v[7];
    int32_t r = coro_step(0, n);
    return r + (int32_t)((a ^ b) + (c ^ d) + (e ^ f) + (g ^ h));
}

int32_t coro_profiled(void) {
#ifdef PION_PROF
    return 1;
#else
    return 0;
#endif
}
'''

CORO_PION = '''
extern "C" fn c_run(tell : Int, n : Int) -> Int = "coro_run"
extern "C" fn c_through(n : Int, v : Ptr) -> Int = "coro_through"
extern "C" fn c_profiled() -> Int = "coro_profiled"

pub fn profiled() -> Bool { (unsafe { c_profiled() }) == 1 }
pub fn on_own_stack(tell : Bool, n : Int) -> Int { unsafe { c_run(if tell { 1 } else { 0 }, n) } }
pub fn through_c(n : Int) -> Int {
  let v : Array[Int64] = [1L, 2L, 3L, 4L, 5L, 6L, 7L, 8L]
  let r = unsafe { c_through(n, array_data_ptr(v)) }
  r + v.length() - 8
}
'''

APP_PION = '''
import "coro"

// One String for each step.
fn work(tag : String, n : Int) -> Int {
  let mut len = 0
  let mut i = 0
  while i < n {
    let s = tag + i.to_string()
    len = len + s.length()
    i = i + 1
  }
  len
}
fn burn(iters : Int) -> Int {
  let mut acc = 1L
  let mut i = 0
  while i < iters {
    acc = (acc * 1103515245L + 12345L) & 0x7fffffffL
    i = i + 1
  }
  (acc & 1L).to_int()
}
fn called_by_c(n : Int) -> Int { work("called_by_c_", n) + 1 }
fn on_told_stack(n : Int) -> Int { (if n > 0 { work("told_", n) } else { burn(-n) }) + 1 }
fn on_untold_stack(n : Int) -> Int { work("untold_", n) + 1 }

pub extern "C" fn step(kind : Int, n : Int) -> Int = "coro_step" {
  if kind == 0 { called_by_c(n) } else if kind == 1 { on_told_stack(n) } else { on_untold_stack(n) }
}

pub fn main(world : World) -> Int {
  io_println(world, "profiled=" + coro::profiled().to_string())
  let mut sum = 0
  for how in world_args(world) {
    if how == "through" { sum = sum + coro::through_c(100) + 1 }
    if how == "told" { sum = sum + coro::on_own_stack(true, 200) + 1 }
    if how == "untold" { sum = sum + coro::on_own_stack(false, 300) + 1 }
    if how == "burn" { sum = sum + coro::on_own_stack(true, -60000000) + 1 }
  }
  if sum >= 0 { 0 } else { 1 }
}

bench "on a stack of its own" {
  bench_loop {
    black_box(coro::on_own_stack(true, 7))
  }
}

test "on a stack of its own" { assert(coro::on_own_stack(true, 7) > 0) }
'''

with tempfile.TemporaryDirectory() as tmp:
    d = Path(tmp)
    env = dict(os.environ, PION_CAS_TRACE="1", PION_CACHE_DIR=str(d / "cas"))
    for path, text in {
        "coro/pion.toml": '[package]\nname = "coro"\nversion = "0.1.0"\n\n[link]\nc_sources = ["native/coro.c"]\n'
                          'cc_flags = ["-O2", "-fomit-frame-pointer"]\n',
        "coro/native/coro.c": CORO_C,
        "coro/src/lib.pion": CORO_PION,
        "app/pion.toml": '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\ncoro = { path = "../coro" }\n',
        "app/src/main.pion": APP_PION,
    }.items():
        (d / path).parent.mkdir(parents=True, exist_ok=True)
        (d / path).write_text(text, encoding="utf-8")

    def pionc(*args: str) -> tuple[str, tuple[str, str]]:
        """Runs pionc: its stdout, and what became of the C object (HIT or MISS, key)."""
        res = subprocess.run([str(compiler), *args], cwd=d / "app", env=env, capture_output=True, text=True, timeout=120)
        assert res.returncode == 0, f"{args} -> {res.returncode}\n{res.stdout}\n{res.stderr}"
        cstub = re.findall(r"^\[cas\] cstub=\S*coro\.c (HIT|MISS) key=([0-9a-f]+)$", res.stderr, re.M)
        assert len(cstub) == 1, f"{args}: {cstub}\n{res.stderr}"
        return res.stdout, cstub[0]

    def functions(report: dict) -> dict[str, dict]:
        return {f["name"]: f for f in report["top_functions"]}

    def alloc(name: str) -> int:
        return fns[name]["cum_alloc_bytes"] if name in fns else 0

    # 1. A plain build knows nothing of it.
    out, (state, plain) = pionc("run", "--release", ".")
    assert out == "profiled=false\n" and state == "MISS", (out, state)

    # 2. Allocations, each with its stack: callers before a C function, and the whole of one that C switched to.
    out, (state, prof) = pionc("run", "--profile=alloc", "--sample-rate", "1", "--json", ".", "--", "through", "told")
    assert state == "MISS" and prof != plain, (state, prof, plain)
    rep = json.loads(out)
    fns = functions(rep)
    assert rep["incomplete_stacks"] == {"cpu": 0, "alloc": 0, "rc": 0}, rep["incomplete_stacks"]
    assert alloc("called_by_c") > 0 and alloc("on_told_stack") > 0, fns
    for caller in ("coro_through", "through_c", "main"):
        assert alloc(caller) >= alloc("called_by_c"), f"{caller} is missing before C: {fns.get(caller)}"
    assert alloc("coro_begin") == alloc("on_told_stack"), fns.get("coro_begin")
    assert alloc("work") == alloc("called_by_c") + alloc("on_told_stack"), fns["work"]
    print(f"OK callers behind C: {alloc('called_by_c')} B, on a stack that C switched to: {alloc('on_told_stack')} B")

    # 3. Nobody told of the stack: every allocation there counts as incomplete, and no caller is made up.
    out, cstub = pionc("run", "--profile=alloc", "--sample-rate", "1", "--json", ".", "--", "told", "untold")
    assert cstub == ("HIT", prof), (cstub, prof)
    rep = json.loads(out)
    fns = functions(rep)
    assert rep["incomplete_stacks"] == {"cpu": 0, "alloc": 300, "rc": 0}, rep["incomplete_stacks"]
    assert alloc("on_told_stack") == alloc("coro_begin") > 0 and alloc("on_untold_stack") == 0, fns
    print("OK a stack that nobody told of: 300 of 300 allocations incomplete")

    # 4. The same for CPU samples. A sample in the C library may end early, so only the rule is exact.
    out, cstub = pionc("run", "--profile=cpu", "--json", ".", "--", "burn")
    assert cstub == ("HIT", prof), (cstub, prof)
    rep = json.loads(out)
    fns = functions(rep)
    early = rep["incomplete_stacks"]["cpu"]
    assert rep["total_cpu_samples"] >= 1 and early < rep["total_cpu_samples"], rep
    assert rep["cpu_stack_mode"] == ("partial" if early else "full"), (rep["cpu_stack_mode"], early)
    assert fns["coro_begin"]["cum_cpu_pct"] >= fns["burn"]["self_cpu_pct"] > 50, (fns["coro_begin"], fns["burn"])
    print(f"OK CPU samples on such a stack: {rep['total_cpu_samples']}, {early} incomplete")

    # 5. `bench` compiles C like `run`; `test --profile` only counts, and takes the plain object.
    out, cstub = pionc("bench", "--profile=alloc", "--sample-rate", "1", "--iters", "1", "--samples", "1", "--json", ".")
    assert cstub == ("HIT", prof), (cstub, prof)
    rep = json.loads(out)
    fns = functions(rep)
    assert rep["managed"]["alloc_count"] == 7 and rep["incomplete_stacks"]["alloc"] == 0, rep
    assert alloc("coro_begin") == alloc("on_told_stack") > 0, fns
    for args in (["test", "--profile=alloc", "."], ["test", "."], ["run", "--release", "."]):
        _, cstub = pionc(*args)
        assert cstub == ("HIT", plain), (args, cstub, plain)
    print("OK C objects: one key for --profile, the other one unchanged")

print("PASS profile_c_stacks")
PY
