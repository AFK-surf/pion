#!/bin/sh
# End-to-end tests for C whose own variables take more than the guard below a
# stack (SPEC.md §6, `c_sources`), on Linux:
#   1. Such a function stops at the guard, whether the size of its variables is
#      known at compile time or not: C and C++ of the root package, C of a
#      dependency and of `[link.test]`, in dev and `--release` builds. `CC` turns
#      the check off here, since some compilers have it on by default: `pionc`
#      has to turn it on.
#   2. `-fno-stack-clash-protection` in `cc_flags` turns it off for that package,
#      and in `[link.dep.<pkg>]` for that dependency: then the function goes on
#      behind the guard, which also shows that this test would notice.
#   3. The objects are kept in the cache like any other.
# Usage: sh tests/e2e/c_stack_guard/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

if [ "$(uname -s)" != Linux ]; then
  echo "SKIP c_stack_guard: only Linux and Android compiles get the flag"
  exit 0
fi

python3 -SI - "$PIONC" <<'PY'
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

compiler = Path(sys.argv[1]).resolve()

# Two functions with 2 MiB of variables, of which they touch the lowest byte alone.
DEEP_H = r'''
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C"
#endif
int32_t guard_try(void (*deep)(int32_t), int32_t asked);

static volatile int32_t deep_at; /* 0, and no compiler knows that */
static volatile char deep_sink;
__attribute__((noinline)) static void deep_fixed(void) {
    volatile char b[2 << 20];
    b[deep_at] = 7;
    deep_sink = b[deep_at];
}
__attribute__((noinline)) static void deep_asked(size_t n) {
    volatile char *b = (volatile char *)__builtin_alloca(n);
    b[deep_at] = 7;
    deep_sink = b[deep_at];
}
static void deep(int32_t asked) {
    if (asked) deep_asked((size_t)(2 << 20) + (size_t)deep_at);
    else deep_fixed();
}
'''

GUARD_C = r'''
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>
#include "deep.h"
#define MiB ((size_t)1 << 20)

/* From low to high: 2 MiB of somebody else, a guard of 1 MiB, a stack of 1 MiB. */
static char *other, *guard, *stack;
static void (*what)(int32_t);
static int32_t how;

static void hit(int sig, siginfo_t *info, void *context) {
    char *at = (char *)info->si_addr;
    (void)sig;
    (void)context;
    _exit(at >= guard && at < stack ? 3 : 4);
}

/* Goes down until 256 KiB of the stack are left. */
__attribute__((noinline)) static void down(void) {
    volatile char b[1024];
    b[0] = 1;
    if ((char *)&b[0] > stack + MiB / 4) down();
    else what(how);
    b[1] = b[0];
}

static void *run(void *arg) {
    static char own[64 << 10];
    stack_t alt = {.ss_sp = own, .ss_size = sizeof own};
    struct sigaction act = {.sa_sigaction = hit, .sa_flags = SA_SIGINFO | SA_ONSTACK};
    if (sigaltstack(&alt, NULL) || sigaction(SIGSEGV, &act, NULL) || sigaction(SIGBUS, &act, NULL)) _exit(9);
    down();
    return arg;
}

/* deep(asked) near the end of a stack: 3 if it stops at the guard, 5 if it goes on and writes behind it. */
int32_t guard_try(void (*deep_one)(int32_t), int32_t asked) {
    pid_t child = fork();
    if (child == 0) {
        pthread_attr_t attr;
        pthread_t thread;
        other = mmap(NULL, 4 * MiB, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (other == MAP_FAILED) _exit(9);
        guard = other + 2 * MiB;
        stack = guard + MiB;
        what = deep_one;
        how = asked;
        memset(other, 0x55, 2 * MiB);
        if (mprotect(guard, MiB, PROT_NONE) || pthread_attr_init(&attr) || pthread_attr_setstack(&attr, stack, MiB) ||
            pthread_create(&thread, &attr, run, NULL) || pthread_join(thread, NULL)) _exit(9);
        for (size_t i = 0; i < 2 * MiB; i++)
            if (other[i] != 0x55) _exit(5);
        _exit(6);
    }
    int status = 0;
    pid_t got;
    do got = waitpid(child, &status, 0); while (got < 0 && errno == EINTR);
    if (child < 0 || got != child) return 9;
    return WIFEXITED(status) ? WEXITSTATUS(status) : 100 + WTERMSIG(status);
}

int32_t dep_try(int32_t asked) { return guard_try(deep, asked); }
'''

DEP_PION = '''
extern "C" fn c_try(asked : Int) -> Int = "dep_try"
pub fn try_deep(asked : Int) -> Int { unsafe { c_try(asked) } }
'''

APP_PION = '''
import "dep"
extern "C" fn c_try(asked : Int) -> Int = "own_try"
extern "C" fn cxx_try(asked : Int) -> Int = "cxx_try"

fn said(code : Int) -> String { match code { 3 => "stops", 5 => "goes on", _ => "error " + code.to_string() } }

pub fn main(world : World) -> Int {
  for asked in [0, 1] {
    let c = said(unsafe { c_try(asked) })
    let cxx = said(unsafe { cxx_try(asked) })
    io_println(world, "c " + c + ", c++ " + cxx + ", dependency " + said(dep::try_deep(asked)))
  }
  0
}
'''

APP_TEST = '''
extern "C" fn c_test_try(asked : Int) -> Int = "test_try"
test "C of link.test stops at the guard" {
  for asked in [0, 1] {
    let code = unsafe { c_test_try(asked) }
    assert(code == 3, "code " + code.to_string())
  }
}
'''

APP_TOML = '''[package]
name = "app"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }

[link]
c_sources = ["native/own.c", "native/own.cpp"]
cc_flags = ["-Wall", "-Werror"]

[link.test]
c_sources = ["native/in_test.c"]
'''


def one(name: str, linkage: str) -> str:
    return f'#include "deep.h"\n{linkage}int32_t {name}(int32_t asked) {{ return guard_try(deep, asked); }}\n'


STOPS = "c stops, c++ stops, dependency stops\n" * 2

with tempfile.TemporaryDirectory() as tmp:
    d = Path(tmp)
    toml = d / "app/pion.toml"
    for path, text in {
        "dep/pion.toml": '[package]\nname = "dep"\nversion = "0.1.0"\n\n[link]\nc_sources = ["native/guard.c"]\n'
                         'libs = ["pthread"]\n',
        "dep/native/deep.h": DEEP_H,
        "dep/native/guard.c": GUARD_C,
        "dep/src/lib.pion": DEP_PION,
        "app/pion.toml": APP_TOML,
        "app/native/deep.h": DEEP_H,
        "app/native/own.c": one("own_try", ""),
        "app/native/own.cpp": one("cxx_try", 'extern "C" '),
        "app/native/in_test.c": one("test_try", ""),
        "app/src/main.pion": APP_PION,
        "app/guard_test.pion": APP_TEST,
    }.items():
        (d / path).parent.mkdir(parents=True, exist_ok=True)
        (d / path).write_text(text, encoding="utf-8")

    def pionc(*args: str, states: str) -> str:
        """Runs pionc: its stdout, where each C object was in the cache (`states`: a pattern) before."""
        res = subprocess.run([str(compiler), *args], cwd=d / "app", env=env, capture_output=True, text=True, timeout=120)
        assert res.returncode == 0, f"{args} -> {res.returncode}\n{res.stdout}\n{res.stderr}"
        cstub = re.findall(r"^\[cas\] cstub=\S*/(\S+) (HIT|MISS) key=", res.stderr, re.M)
        assert len(cstub) >= 3 and all(re.fullmatch(states, s) for _, s in cstub), f"{args}: {cstub}\n{res.stderr}"
        return res.stdout

    off = "-fno-stack-clash-protection"
    for cc, cxx in (("cc", "c++"), ("clang", "clang++")):
        # A Clang that is not there, or that does not know the flag for this processor (ARM64 before 18).
        if cc == "clang" and (not (shutil.which(cc) and shutil.which(cxx)) or subprocess.run(
                [cc, "-Werror", "-fstack-clash-protection", "-x", "c", "-c", "-", "-o", str(d / "x.o")], input=b"", capture_output=True).returncode):
            print("SKIP clang")
            continue
        env = dict(os.environ, PION_CAS_TRACE="1", PION_CACHE_DIR=str(d / f"cas-{cc}"), CC=f"{cc} {off}", CXX=f"{cxx} {off}")
        toml.write_text(APP_TOML, encoding="utf-8")
        assert (out := pionc("run", ".", states="MISS")) == STOPS, out
        assert (out := pionc("run", ".", states="HIT")) == STOPS, out
        assert (out := pionc("run", "--release", ".", states="HIT|MISS")) == STOPS, out
        pionc("test", ".", states="HIT|MISS")
        print(f"OK {cc}: C and C++ of the package, of a dependency and of [link.test] stop at the guard")

        toml.write_text(APP_TOML.replace('"-Werror"', f'"-Werror", "{off}"'), encoding="utf-8")
        assert (out := pionc("run", ".", states="HIT|MISS")) == STOPS.replace("c stops, c++ stops", "c goes on, c++ goes on"), out
        toml.write_text(APP_TOML + f'\n[link.dep.dep]\ncc_flags = ["{off}"]\n', encoding="utf-8")
        assert (out := pionc("run", ".", states="HIT|MISS")) == STOPS.replace("dependency stops", "dependency goes on"), out
        print(f"OK {cc}: {off} turns it off for one package")

print("PASS c_stack_guard")
PY
