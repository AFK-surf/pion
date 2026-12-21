"""Bound an overlapping optional stage, then recheck the budget just before upload."""
import pathlib
import runpy
import subprocess
import sys
import time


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


if __name__ == "__main__":
    if len(sys.argv) == 1:
        handoff()
    else:
        pathlib.Path("stage.outputs").write_bytes(b"")
        sys.exit(subprocess.run([sys.executable, "scripts/ci-toolchain.py", "stage",
                                 "--pionc", sys.argv[1]], timeout=45).returncode)
