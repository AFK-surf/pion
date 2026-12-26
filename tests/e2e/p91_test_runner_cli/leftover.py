"""A process a test leaves behind, holding its output pipe, does not hold the run."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

LIB = """extern "C" fn c_system(cmd : Ptr) -> Int = "system"

pub fn sh(cmd : String) -> Int {
  let z = cmd + "\\0"
  unsafe { c_system(str_data_ptr(z)) }
}
"""
SIZE = 300000

compiler = sys.argv[1]
with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR")) as temp:
    temp = Path(temp)
    env = dict(os.environ, PION_CACHE_DIR=str(temp / "cas"), HOLD=str(temp / "hold"))
    os.mkfifo(temp / "hold")
    # Open for both, so the tests below open it at once. Their readers end when
    # this is closed, whatever happened.
    hold = os.open(temp / "hold", os.O_RDWR)
    pkg = temp / "leftover"
    (pkg / "src").mkdir(parents=True)
    (pkg / "pion.toml").write_text('[package]\nname = "leftover"\nversion = "0.1.0"\n')
    (pkg / "src" / "lib.pion").write_text(LIB)
    # The reader keeps stdout and stderr until the run is over; what the test
    # process and its other children wrote before it exited is all there.
    leave = 'test "leave" { assert(sh("exec 3< \\"$HOLD\\"; read x <&3 &") == 0, "leave") }\n'
    # Never quiet; ends by itself once the runner has closed the pipe.
    chatty = 'test "chatty" { assert(sh("while echo tick; do :; done 2> /dev/null &") == 0, "chatty") }\n'
    fill = f'test "fill" {{ assert(sh("head -c {SIZE} /dev/zero | tr \'\\\\000\' x; echo; echo end") == 0, "fill") }}\n'
    try:
        for name, tests in (("one", leave), ("batch", leave + fill), ("chatty", chatty)):
            (pkg / "src" / "lib_test.pion").write_text(tests)
            for flags in ((), ("--json",), ("--jobs", "1")):
                r = subprocess.run([compiler, "test", *flags, str(pkg)], env=env, capture_output=True, text=True, timeout=30)
                assert r.returncode == 0, (name, flags, r.stdout[-2000:], r.stderr[-2000:])
                if name == "batch" and "--json" not in flags:
                    assert "x" * SIZE + "\nend\n" in r.stdout, (flags, len(r.stdout), r.stdout[-200:])
    finally:
        os.close(hold)
print("PASS: a process left behind does not hold the run")
