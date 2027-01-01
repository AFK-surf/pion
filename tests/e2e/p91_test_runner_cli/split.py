"""An idle worker takes the tests a slow batch has not started, while it runs."""
import concurrent.futures
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


def seed_ccver(cas_dir):
    seed = os.environ.get("PION_E2E_CCVER_SEED", "")
    if os.environ.get("TOOLCHAINS") or not seed or not os.path.isdir(seed):
        return
    dst = Path(cas_dir) / "ccver"
    if dst.exists():
        return
    files = [Path(seed) / n for n in os.listdir(seed)]
    files = [p for p in files if p.is_file() and not p.is_symlink()]
    if not files:
        return
    try:
        dst.mkdir(parents=True, exist_ok=True)
        for p in files:
            shutil.copy2(p, dst / p.name)
    except OSError:
        pass

LIB = """extern "C" fn c_system(cmd : Ptr) -> Int = "system"

pub fn sh(cmd : String) -> Int {
  let z = cmd + "\\0"
  unsafe { c_system(str_data_ptr(z)) }
}
"""


def test(name, cmd, code=0):
    return f'test "{name}" {{\n  assert(sh("{cmd}") == {code}, "{name}")\n}}\n'


# The process whose first test is test 0 (`bin -3 <token> -<fd + 2> 0 ...`) waits
# for FIFO `e` before `main`, and then sets `SPLIT_FIRST`.
LATE_C = """#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
__attribute__((constructor)) static void start(int argc, char **argv) {
  char path[4096], c;
  if (argc < 5 || strcmp(argv[4], "0") != 0) return;
  snprintf(path, sizeof path, "%s/e", getenv("SPLIT_DIR"));
  if (read(open(path, O_RDONLY), &c, 1) < 0) abort();
  setenv("SPLIT_FIRST", "1", 1);
}
"""
# `hook` makes the process that calls it fail at exit, after its last test;
# `shut` closes every descriptor but the standard ones; `reuse` then opens others
# in their place, which are at their end, and `block` ones that never have data.
HOOK_C = """#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>
static void fail(void) { _exit(7); }
int hook(void) { return atexit(fail); }
int shut(void) {
  for (int fd = 3; fd < 256; fd++) close(fd);
  return 0;
}
int reuse(void) {
  shut();
  for (int i = 0; i < 64; i++) open("/dev/null", O_RDONLY);
  return 0;
}
int block(void) {
  int fds[2];
  shut();
  for (int i = 0; i < 32; i++) if (pipe(fds) != 0) return 1;
  return 0;
}
"""

compiler = sys.argv[1]
with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR")) as temp:
    temp = Path(temp)
    cas = temp / "cas"
    seed_ccver(cas)
    env = dict(os.environ, PION_CACHE_DIR=str(cas), SPLIT_DIR=str(temp), PION_TEST_SPLIT_AFTER_MS="20")

    def run(name, tests, *flags, c="", shell=(), extra_env=None):
        link = '[link]\nc_sources = ["slow.c"]\n' if c else ""
        pkg = temp / name
        (pkg / "src").mkdir(parents=True, exist_ok=True)
        (pkg / "pion.toml").write_text(f'[package]\nname = "{name}"\nversion = "0.1.0"\n{link}')
        (pkg / "src" / "lib.pion").write_text(LIB)
        (pkg / "slow.c").write_text(c)
        (pkg / "src" / "lib_test.pion").write_text("".join(tests))
        run_env = env if not extra_env else {**env, **extra_env}
        r = subprocess.run([*shell, compiler, "test", *flags, str(pkg)], env=run_env, capture_output=True, text=True, timeout=60)
        return r.returncode, r.stdout

    for fifo in ("a", "b", "c", "d", "e", "f"):
        os.mkfifo(temp / fifo)
    # Each `wait` blocks until a later test of its own batch writes: the run
    # ends only if that test starts in another process while `wait` still runs.
    # No sleep: opening a FIFO waits for the other side.
    wait = lambda f: test("wait_" + f, f"read x < $SPLIT_DIR/{f}")
    tell = lambda f: test("tell_" + f, f"echo go > $SPLIT_DIR/{f}")
    once = test("once", "echo ran >> $SPLIT_DIR/once; echo said")
    # Two processes, then three: the second piece is divided again.
    for name, tests in (("two", [wait("a"), once, tell("a")]), ("three", [wait("a"), wait("b"), once, tell("b"), tell("a")])):
        for flags in (("--jobs", "4"), ("--jobs", "1", "--run-jobs", "3")):
            (temp / "once").unlink(missing_ok=True)
            code, out = run(name, tests, *flags)
            assert code == 0 and f"{len(tests)} passed; 0 failed" in out, out
            assert out.count("said\n") == 1, out
            assert (temp / "once").read_text() == "ran\n", "a test ran twice"
    # A failure in the taken tests reads as in one process.
    fails = [wait("c"), tell("c"), test("bad", "exit 3"), test("after", "echo after")]
    code, split = run("fails", fails, "--jobs", "4", "--json")
    whole = [test("wait_c", "true"), test("tell_c", "true"), *fails[2:]]
    serial = run("fails", whole, "--jobs", "1", "--json")
    assert (code, split) == serial and code == 1, (split, serial)
    # A process that has not reached its first test keeps it: only another one
    # lets it start, and then waits for that test.
    code, out = run("late", [test("first", "[ $SPLIT_FIRST ] && echo said && echo go > $SPLIT_DIR/f"), tell("e"), wait("f")], "--jobs", "4", c=LATE_C)
    assert code == 0 and "3 passed; 0 failed" in out and out.count("said\n") == 1, out
    # The taken tests end in a failure at exit: all run again, and what the
    # first process printed is shown once.
    once = lambda name, cmd: test(name, f"[ -e $SPLIT_DIR/met ] || {{ {cmd}; }}; echo {name}")
    call = lambda f: f'extern "C" fn c_{f}() -> Int = "{f}"\ntest "{f}" {{ assert(unsafe {{ c_{f}() }} == 0, "{f}") }}\n'
    late = [once("wait_d", "read x < $SPLIT_DIR/d && : > $SPLIT_DIR/met"), once("tell_d", "echo go > $SPLIT_DIR/d"), call("hook")]
    code, out = run("exits", late, "--jobs", "4", c=HOOK_C)
    assert out.count("wait_d\n") == 1 and out.count("tell_d\n") == 1, out
    assert code == 1 and "2 passed; 1 failed; 2 isolated reruns" in out, out
    # A process that can no longer read its pipe does not know what is left to it:
    # its other tests run again, and none counts as passed without having run. The
    # first one may run again only after a wrong end of file.
    for f, runs in (("shut", (1,)), ("reuse", (1, 2)), ("block", (1,))):
        seen = test("seen", f"echo ran >> $SPLIT_DIR/seen_{f}")
        code, out = run(
            f,
            [seen, call(f), test("bad", "exit 3"), test("after", "true")],
            "--jobs",
            "4",
            c=HOOK_C,
            extra_env={"PION_TEST_SPLIT_AFTER_MS": "60000"},
        )
        assert code == 1 and "bad ... FAILED" in out and "3 passed; 1 failed" in out, (f, out)
        assert (temp / f"seen_{f}").read_text() in ["ran\n" * n for n in runs], f
    # Without standard input the pipe could take its number: the batch runs whole.
    code, out = run("nostdin", [test("one", "true"), test("other", "true")], "--jobs", "4", shell=("sh", "-c", 'exec "$@" <&-', "sh"))
    assert code == 0 and "2 passed; 0 failed" in out and "isolated" not in out, out
    # Invalid PION_TEST_SPLIT_AFTER_MS values fall back cleanly to the 500 ms default.
    # Build one shared package and run all four invalid env values concurrently against it.
    fb_pkg = temp / "fb_pkg"
    (fb_pkg / "src").mkdir(parents=True, exist_ok=True)
    (fb_pkg / "pion.toml").write_text('[package]\nname = "fb_pkg"\nversion = "0.1.0"\n')
    (fb_pkg / "src" / "lib.pion").write_text(LIB)
    (fb_pkg / "src" / "lib_test.pion").write_text(
        "".join([test("wait_fb", "read x < $FB_FIFO"), test("mid", "echo mid"), test("tell_fb", "echo go > $FB_FIFO")])
    )
    warm = subprocess.run([compiler, "test", "--no-run", str(fb_pkg)], env=env, capture_output=True, text=True, timeout=60)
    assert warm.returncode == 0, warm.stdout + warm.stderr

    def check_fallback(idx_bad):
        idx, bad = idx_bad
        fifo_path = temp / f"fb_fifo_{idx}"
        os.mkfifo(fifo_path)
        run_env = {**env, "PION_TEST_SPLIT_AFTER_MS": bad, "FB_FIFO": str(fifo_path)}
        t0 = time.monotonic()
        r = subprocess.run(
            [compiler, "test", "--no-test-cache", "--jobs", "4", str(fb_pkg)],
            env=run_env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        dt = time.monotonic() - t0
        assert r.returncode == 0 and "3 passed; 0 failed" in r.stdout, (bad, r.returncode, r.stdout)
        assert dt >= 0.4, f"PION_TEST_SPLIT_AFTER_MS={bad!r} did not fall back to 500 ms (took {dt:.3f}s)"

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
        list(ex.map(check_fallback, enumerate(("abc", "0", "-5", "60001"))))
print("PASS: slow batches divided while they run")
