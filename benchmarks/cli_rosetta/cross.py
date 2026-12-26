#!/usr/bin/env python3
"""Builds every relman-min implementation for five targets from this machine,
with only the toolchains `run.py` uses (no extra cross linkers, sysroots or
target libraries installed), and records which targets come out.

    python3 benchmarks/cli_rosetta/cross.py --pionc <pionc> [--out FILE]

Pion: one `pionc build --target a,b,...`. Go: one `go build` per target with
GOOS / GOARCH. Zig: one `zig build-exe -target` per target. Rust: one
`cargo build --target` per target. C: one `zig cc -target` per target (the
closest thing to a cross C compiler that is already here).
"""
import argparse
import json
import os
import shutil
import subprocess
import tempfile
import time
import sys

# Output is UTF-8 whatever the locale says (a Windows console or pipe
# defaults to cp1252, and a caller decodes this output as UTF-8).
sys.stdout.reconfigure(encoding="utf-8")
sys.stderr.reconfigure(encoding="utf-8")

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
TARGETS = ["macos-arm64", "linux-x86_64", "linux-arm64", "windows-x86_64", "windows-arm64"]
PION = {"macos-arm64": "arm64_apple", "linux-x86_64": "amd64_sysv-gnu.2.28", "linux-arm64": "arm64-gnu.2.28",
        "windows-x86_64": "amd64_win", "windows-arm64": "arm64_win"}
GO = {"macos-arm64": ("darwin", "arm64"), "linux-x86_64": ("linux", "amd64"), "linux-arm64": ("linux", "arm64"),
      "windows-x86_64": ("windows", "amd64"), "windows-arm64": ("windows", "arm64")}
ZIG = {"macos-arm64": "aarch64-macos", "linux-x86_64": "x86_64-linux-gnu.2.28", "linux-arm64": "aarch64-linux-gnu.2.28",
       "windows-x86_64": "x86_64-windows-gnu", "windows-arm64": "aarch64-windows-gnu"}
RUST = {"macos-arm64": "aarch64-apple-darwin", "linux-x86_64": "x86_64-unknown-linux-gnu", "linux-arm64": "aarch64-unknown-linux-gnu",
        "windows-x86_64": "x86_64-pc-windows-gnu", "windows-arm64": "aarch64-pc-windows-gnullvm"}


def sh(cmd, env=None, cwd=None):
    e = dict(os.environ)
    e.update(env or {})
    t0 = time.time()
    p = subprocess.run(cmd, env=e, cwd=cwd, capture_output=True, text=True, encoding="utf-8")
    out = (p.stdout + p.stderr).strip().splitlines()
    first_error = next((l.strip() for l in out if "error" in l.lower()), out[-1].strip() if out else "")
    return p.returncode == 0, round(time.time() - t0, 2), p.stdout, first_error[:200]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pionc", required=True)
    ap.add_argument("--out", default=os.path.join(tempfile.gettempdir(), "cli_rosetta_cross.json"))
    a = ap.parse_args()
    zig = shutil.which("zig")
    work = tempfile.mkdtemp(prefix="cli-rosetta-cross-")
    res = {}
    try:
        # Pion: one command for all five.
        ok, t, out, err = sh([os.path.abspath(a.pionc), "build", "--release", "--strip", "--json", "--target",
                              ",".join(PION[x] for x in TARGETS), "-o", os.path.join(work, "pion"),
                              os.path.join(ROOT, "examples/relman-min")], env={"PION_CACHE_DIR": os.path.join(work, "pc")})
        j = json.loads(out[out.index("{"):out.rindex("}") + 1])
        by = {x["target"]: x for x in j["targets"]}
        res["pion"] = {"commands": 1, "seconds": t, "targets": {
            x: (by[PION[x]]["bytes"] if by[PION[x]]["ok"] else "failed: " + next((l for l in by[PION[x]]["output"].splitlines() if "error" in l), "")[:200].replace(ROOT + "/", ""))
            for x in TARGETS}}
        r = {}
        for x in TARGETS:
            o = os.path.join(work, "go-" + x)
            ok, t, _, err = sh(["go", "build", "-trimpath", "-ldflags=-s -w", "-o", o, "."],
                               env={"GOOS": GO[x][0], "GOARCH": GO[x][1], "CGO_ENABLED": "0", "GOFLAGS": "-mod=mod"}, cwd=os.path.join(HERE, "go_flag"))
            r[x] = os.path.getsize(o) if ok else "failed: " + err
        res["go (flag, CGO_ENABLED=0)"] = {"commands": len(TARGETS), "targets": r}
        r = {}
        for x in TARGETS:
            o = os.path.join(work, "zig-" + x)
            ok, t, _, err = sh([zig, "build-exe", "-OReleaseSmall", "-fstrip", "-target", ZIG[x], os.path.join(HERE, "zig/main.zig"),
                                "-femit-bin=" + o, "--cache-dir", os.path.join(work, "zc"), "--global-cache-dir", os.path.join(work, "zc")])
            r[x] = (os.path.getsize(o) if os.path.exists(o) else os.path.getsize(o + ".exe")) if ok else "failed: " + err
        res["zig"] = {"commands": len(TARGETS), "targets": r}
        r = {}
        for x in TARGETS:
            ok, t, _, err = sh([shutil.which("cargo") or os.path.expanduser("~/.cargo/bin/cargo"), "build", "--release", "--locked", "-q", "--target", RUST[x]],
                               env={"CARGO_TARGET_DIR": os.path.join(work, "rt")}, cwd=os.path.join(HERE, "rust_lexopt"))
            r[x] = "ok" if ok else "failed: " + err
        res["rust (lexopt + minreq)"] = {"commands": len(TARGETS), "targets": r}
        r = {}
        for x in TARGETS:
            o = os.path.join(work, "c-" + x)
            ok, t, _, err = sh([zig, "cc", "-Os", "-s", "-target", ZIG[x], "-o", o, os.path.join(HERE, "c/relman_min.c"), "-lcurl"])
            r[x] = os.path.getsize(o) if ok else "failed: " + err
        res["c (zig cc + libcurl)"] = {"commands": len(TARGETS), "targets": r}
    finally:
        shutil.rmtree(work, ignore_errors=True)
    json.dump(res, open(a.out, "w", encoding="utf-8"), indent=1)
    for k, v in res.items():
        print(k, v["commands"], "command(s)")
        for x, s in v["targets"].items():
            print("   ", x, s)


if __name__ == "__main__":
    main()
