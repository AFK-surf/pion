#!/usr/bin/env python3
"""Check every package in one or more repos with old and new pionc binaries,
comparing diagnostics by (code, file, line) to report added and removed errors.

Usage:
    ecosystem-diff.py --old PIONC --new PIONC --src PION_SRC [--no-tests] [-j 10] REPO [REPO ...]

Repo directories are read-only; caches are stored in a temporary directory.
Exits 1 if any new diagnostics appear, 0 otherwise.
"""
import argparse, collections, concurrent.futures as cf, json, os, subprocess, sys, tempfile, time

ap = argparse.ArgumentParser(description="Diff pionc check diagnostics across repos.")
for x in ("--old", "--new", "--src"):
    ap.add_argument(x, required=True)
ap.add_argument("--no-tests", action="store_true")
ap.add_argument("-j", type=int, default=10)
ap.add_argument("repos", nargs="+")
a = ap.parse_args()
pionc = {"old": os.path.abspath(a.old), "new": os.path.abspath(a.new)}
view = [] if a.no_tests else ["--include-tests"]
pkgs = []
for r in a.repos:
    for d, ds, fs in os.walk(os.path.abspath(r)):
        ds[:] = [x for x in ds if x not in (".git", "node_modules")]
        if "pion.toml" in fs:
            with open(f"{d}/pion.toml", errors="replace") as f:
                if "[package]" in f.read():
                    pkgs.append((r, d))


def check(job):
    v, r, d = job
    env = dict(
        os.environ,
        PION_CACHE_DIR=f"{tmp}/{v}",
        PION_CACHE_MAX_MB="1500",
        PION_SRC=os.path.abspath(a.src),
    )
    try:
        p = subprocess.run(
            [pionc[v], "check", "--json", *view, "--offline", "--jobs", "1", d],
            env=env,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=120,
        )
        ds = json.loads(p.stdout).get("diagnostics") or []
    except (subprocess.TimeoutExpired, ValueError) as e:
        return v, r, d, collections.Counter({("NO_RESULT", type(e).__name__, 0): 1})
    return v, r, d, collections.Counter(
        (
            x.get("code"),
            os.path.relpath(x.get("file") or d, d)
            if os.path.isabs(x.get("file") or "")
            else x.get("file"),
            x.get("line"),
        )
        for x in ds
    )


t0, got = time.time(), collections.defaultdict(dict)
with tempfile.TemporaryDirectory(prefix="eco-diff-") as tmp, cf.ThreadPoolExecutor(a.j) as ex:
    for v, r, d, c in ex.map(check, [(v, r, d) for r, d in pkgs for v in ("old", "new")]):
        got[(r, d)][v] = c
rows, lines = collections.defaultdict(collections.Counter), []
for (r, d), m in got.items():
    add, gone, s = m["new"] - m["old"], m["old"] - m["new"], rows[r]
    s["n"] += 1
    s["ok"] += not m["old"] and not m["new"]
    s["both_bad"] += bool(m["old"]) and bool(m["new"])
    s["add"] += sum(add.values())
    s["gone"] += sum(gone.values())
    s["none"] += any(k[0] == "NO_RESULT" for k in m["new"] + m["old"])
    lines += [
        f"{sign} {k[0]}  {os.path.relpath(d, r)}/{k[1]}:{k[2]}  x{n}"
        for sign, c in (("+", add), ("-", gone))
        for k, n in c.items()
    ]
print(
    f"View: {'prod' if a.no_tests else 'with tests'}\n\n"
    "| Repo | Packages | Both ok | Both failing | No result | Added | Removed |\n"
    "|---|---|---|---|---|---|---|"
)
for r, s in rows.items():
    print(
        f"| {os.path.basename(os.path.normpath(r))} | {s['n']} | {s['ok']} "
        f"| {s['both_bad']} | {s['none']} | {s['add']} | {s['gone']} |"
    )
print("\n" + "\n".join(lines[:200]) + f"\nElapsed: {time.time() - t0:.1f}s")
sys.exit(1 if any(s["add"] for s in rows.values()) else 0)
