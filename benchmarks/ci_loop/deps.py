#!/usr/bin/env python3
"""Which crates `cargo test -p <crate>` compiles for each Rust library of loop.py, split into the
library with what it needs to build and run, and what only its tests and benchmarks need.

    python3 benchmarks/ci_loop/deps.py --work <dir> --out deps.json

Clones each library at the tag loop.py measures, runs `cargo fetch`, then `cargo tree -e normal,build`
against `cargo tree -e normal,build,dev` for x86_64-unknown-linux-gnu. A package is counted once
(cargo's `Compiling` lines count a crate with a build script or a proc-macro twice).
Python 3 standard library only; needs git and cargo.
"""
import argparse
import json
import os
import subprocess

LIBS = [("semver", "dtolnay/semver", "1.0.28", "semver"), ("url", "servo/rust-url", "v2.5.9", "url"),
        ("toml", "toml-rs/toml", "toml-v1.2.2", "toml"), ("markdown", "pulldown-cmark/pulldown-cmark", "v0.13.1", "pulldown-cmark"),
        ("unicode_segment", "unicode-rs/unicode-segmentation", "v1.12.0", "unicode-segmentation"),
        ("csv", "BurntSushi/rust-csv", "1.4.0", "csv"), ("glob", "BurntSushi/ripgrep", "globset-0.4.18", "globset")]


def tree(repo, crate, edges, depth=None):
    cmd = ["cargo", "tree", "-q", "--offline", "-p", crate, "-e", edges, "--target", "x86_64-unknown-linux-gnu", "--prefix", "none"]
    if depth is not None:
        cmd += ["--depth", str(depth)]
    out = subprocess.run(cmd, cwd=repo, stdout=subprocess.PIPE, text=True, check=True).stdout
    return [l.split()[0] for l in out.splitlines() if l.strip()]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--work", required=True)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    os.makedirs(a.work, exist_ok=True)
    pairs = []
    for name, repo, tag, crate in LIBS:
        d = os.path.join(a.work, name)
        if not os.path.isdir(d):
            subprocess.run(["git", "clone", "-q", "--depth", "1", "--branch", tag, f"https://github.com/{repo}.git", d], check=True)
        if not os.path.exists(os.path.join(d, "Cargo.lock")):
            subprocess.run(["cargo", "generate-lockfile"], cwd=d, check=True)
        subprocess.run(["cargo", "fetch", "-q"], cwd=d, check=True)
        lib = sorted(set(tree(d, crate, "normal,build")))
        every = sorted(set(tree(d, crate, "normal,build,dev")))
        direct = sorted(set(tree(d, crate, "dev", depth=1)[1:]))
        pairs.append({"package": name, "against": f"{repo} {tag}", "crate": crate, "library_and_runtime_crates": lib,
                      "test_only_crates": sorted(set(every) - set(lib)), "direct_dev_dependencies": direct,
                      "counts": {"library_and_runtime": len(lib), "test_only": len(every) - len(lib), "total": len(every)}})
    with open(a.out, "w") as f:
        json.dump({"suite": "ci_loop_deps", "pairs": pairs}, f, indent=1)
        f.write("\n")


if __name__ == "__main__":
    main()
