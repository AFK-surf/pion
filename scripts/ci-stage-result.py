"""Bound an overlapping optional stage, then recheck the budget just before upload."""
import os
import pathlib
import runpy
import subprocess
import sys
import time


def stage_timeout_s(tc=None, now=None):
    """Outer timeout for `ci-toolchain.py stage`, aligned with its own watchdog."""
    if tc is None:
        tc = runpy.run_path("scripts/ci-toolchain.py")
    start = tc["job_start"]()
    if start is None:
        return float(55 + tc["GRACE_S"] + 5)
    if now is None:
        now = time.time()
    rem = (start + tc["handoff_by"](tc["host_platform"]())) - now
    return max(1.0, rem + tc["GRACE_S"] + 2.0)


def handoff():
    tc = runpy.run_path("scripts/ci-toolchain.py")
    status = pathlib.Path("stage.status").read_text().strip()
    lines = pathlib.Path("stage.outputs").read_text(encoding="utf-8").splitlines()
    outputs = dict(line.split("=", 1) for line in lines)
    reason = outputs.get("reason", "stage exit " + status)
    if outputs.get("handoff") == "true":
        if status != "0":
            reason = "stage exit " + status
        elif tc["handoff_ok"](time.time() - tc["job_start"](), tc["host_platform"]()):
            tc["write_outputs"]({"reason": reason, "handoff": "true"})
            return
        else:
            reason = "not handed off: required work finished past the upload deadline"
    tc["write_output"]("reason", reason)


def run_stage(pionc):
    tc = runpy.run_path("scripts/ci-toolchain.py")
    out_path = pathlib.Path(os.environ.get("GITHUB_OUTPUT") or "stage.outputs")
    out_path.write_bytes(b"")
    timeout = stage_timeout_s(tc)
    try:
        return subprocess.run([sys.executable, "scripts/ci-toolchain.py", "stage",
                               "--pionc", pionc], timeout=timeout).returncode
    except subprocess.TimeoutExpired:
        reason = f"stage timed out after {timeout:.0f}s (outer guard)"
        out_path.write_text(f"reason={reason}\n", encoding="utf-8")
        print(f"::warning title=toolchain not staged::{reason}", flush=True)
        return 124


if __name__ == "__main__":
    if len(sys.argv) == 1:
        handoff()
    else:
        sys.exit(run_stage(sys.argv[1]))
