#!/usr/bin/env python3
"""Puts the outputs of this directory's scripts into benchmarks/results/ci-loop.linux-x86_64.json.

    python3 benchmarks/ci_loop/assemble.py OUT.json --a a.json --fair af.json --same-program x.json \
        --semver-program x_semver.json --breakdown breakdown.json --b-test b.json --b-build bn.json \
        --gate gate.json --correctness correctness.json --deps deps.json --scale scale.json

`loop.py`, `same_program.py`, `deps.py` and `scale.py` write their inputs as they are. Three are put
together by hand, and each says from what in its own `how` / `what`: `gate.json` from `gate.sh`'s
rows.jsonl, `correctness.json` from each package's `audit/run_audit.sh` log, `breakdown.json` from
the bench programs re-run with their work split apart.

Each input is kept as it was written, under its own key. Three keys repeat what is quoted outside
this file: `totals` (building the seven Rust libraries), `run_like_for_like` (run time of the four
libraries whose two sides do the same work, release builds) and `headline` (the same library and
the same tests on both sides).
Python 3 standard library only.
"""
import argparse
import json
import os
import subprocess
import sys

RUST = ["semver", "url", "toml_rs", "markdown", "unicode_segment", "csv", "glob"]
# Run time is published as a comparison only where both libraries do the same work. `semver` is the
# one such pair. In toml, glob and unicode_segment the Rust library does more (all matching rules,
# source positions plus serde, a backwards and chunked cursor): their times are kept with the reason
# and the split-apart measurements (`--breakdown`). url, csv and markdown stay in `same_program`.
LIKE_FOR_LIKE = ["semver"]
DIFFERENT_DESIGN = ["toml", "glob", "unicode_segment"]


def load(p):
    with open(p) as f:
        return json.load(f)


def total(rows, ids, side, key):
    return round(sum(rows[i][side][key]["median_s"] for i in ids), 4)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    for k in ("a", "fair", "same-program", "semver-program", "breakdown", "b-test", "b-build", "gate", "correctness", "deps", "scale"):
        ap.add_argument("--" + k, required=True)
    a = ap.parse_args()
    per = load(a.a)
    rows = {r["id"]: r for r in per["pairs"]}
    fair = load(a.fair)["pairs"][0]
    p, o = fair["pion"], fair["other"]
    head = {
        "what": "dtolnay/semver 1.0.28 against Pion's port: the same tests (upstream's, ported), no dependency on either side "
                "(upstream's benchmark-only dev-dependency removed), output of the library checked identical on 166,458 inputs",
        "pion_tests": p["tests"], "cargo_tests": o["tests"],
        "clean_build_and_test_s": {"pion": p["cold"]["median_s"], "cargo": o["cold"]["median_s"]},
        "after_one_line_change_s": {"pion": p["edit"]["median_s"], "cargo": o["edit"]["median_s"]},
        "nothing_changed_s": {"pion": p["warm"]["median_s"], "cargo": o["warm"]["median_s"]},
        "build_only_s": {"pion": p["build_only_cold"]["median_s"], "cargo": o["build_only_cold"]["median_s"]},
        "build_bytes": {"pion": p["build_bytes_cold"], "cargo": o["build_bytes_cold"]},
        "cargo_release_clean_build_and_test_s": fair["other_release"]["cold"]["median_s"],
    }
    totals = {}
    for name, ids in (("rust_7", RUST), ("rust_6_without_unicode_segment", [i for i in RUST if i != "unicode_segment"])):
        t = {k: {"pion": total(rows, ids, "pion", k), "cargo": total(rows, ids, "other", k)} for k in ("cold", "warm", "edit", "build_only_cold")}
        t["build_bytes"] = {"pion": sum(rows[i]["pion"]["build_bytes_cold"] for i in ids),
                            "cargo": sum(rows[i]["other"]["build_bytes_cold"] for i in ids),
                            "cargo_without_debuginfo": sum(rows[i]["other"]["cold_without_debuginfo"]["build_bytes_cold"] for i in ids)}
        t["libraries"] = ids
        totals[name] = t
    progs = {r["id"]: (r, load(a.same_program)) for r in load(a.same_program)["pairs"]}
    sv = load(a.semver_program)
    progs["semver"] = (next(r for r in sv["pairs"] if r["id"] == "semver"), sv)
    run = []
    for i in LIKE_FOR_LIKE + DIFFERENT_DESIGN:
        r, src = progs[i]
        runs = []
        for w in r["runs"]:
            assert w["stdout_identical"], (i, w["name"])
            pr, rr = w["results"]["pion_release"], w["results"]["rust_release"]
            runs.append({"name": w["name"], "stdout_sha256": w["stdout_sha256"],
                         "pion_release": {"median_s": round(pr["median_ms"] / 1000, 4), "samples_s": [round(v / 1000, 4) for v in pr["samples_ms"]]},
                         "rust_release": {"median_s": round(rr["median_ms"] / 1000, 4), "samples_s": [round(v / 1000, 4) for v in rr["samples_ms"]]},
                         "rust_over_pion": round(rr["median_ms"] / pr["median_ms"], 2)})
        run.append({"id": i, "like_for_like": i in LIKE_FOR_LIKE, "package": r["package"], "against": r["against"],
                    "pion_packages_commit": src["pion_packages_commit"], "date": src["date"],
                    "pion_command": r["build"]["pion_release"]["command"], "rust_command": r["build"]["rust_release"]["command"],
                    "runs": runs})
    doc = {
        "suite": "ci_loop",
        "date": per["date"], "host": per["host"], "toolchains": per["toolchains"],
        "pion_commit": per["pion_commit"], "pion_packages_commit": per["pion_packages_commit"],
        "run_like_for_like": {
            "what": "each library's bench program built by `pionc build --release` and by `cargo build --release` (default profile), "
                    "run on the same input with byte-identical output; wall time, median of 7 rounds. `like_for_like` is true only "
                    "where the two libraries do the same work (semver); in the other three the Rust library does more, see `why`",
            "pairs": run,
            "why": load(a.breakdown),
        },
        "headline": head,
        "totals": totals,
        "per_library": per,
        "semver_same_tests": load(a.fair),
        "same_program": load(a.same_program),
        "same_program_semver_after_fix": sv,
        "worktrees_build_and_test": load(a.b_test),
        "worktrees_build_only": load(a.b_build),
        "package_gate": load(a.gate),
        "correctness": load(a.correctness),
        "dependencies": load(a.deps),
        "scale": load(a.scale),
    }
    with open(a.out, "w") as f:
        json.dump(doc, f, indent=1)
        f.write("\n")
    repo_root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    subprocess.run(
        [sys.executable, os.path.join(repo_root, "scripts", "bench-tables.py"), "--stamp-hashes", a.out, "--suite", "ci_loop"],
        check=True,
    )


if __name__ == "__main__":
    main()
