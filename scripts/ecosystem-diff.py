#!/usr/bin/env python3
"""Check every package in one or more repos with old and new pionc binaries,
comparing diagnostics by (code, file, line) to report added and removed errors.

Usage:
    ecosystem-diff.py --old PIONC --new PIONC --src PION_SRC [--no-tests] [-j 10] REPO [REPO ...]

Repo directories are read-only; caches are stored in a temporary directory.
Exits 1 if any new diagnostics appear, 2 if no new diagnostics appear but any
package produced NO_RESULT (timeout, crash, OSError, non-zero exit without
diagnostics, or invalid JSON output), and 0 otherwise.
"""
import argparse, collections, concurrent.futures as cf, json, os, subprocess, sys, tempfile, time


def _with_stderr(label, stderr):
    first = next((ln.strip() for ln in (stderr or "").splitlines() if ln.strip()), "")
    return f"{label} ({first[:80]})" if first else label


def parse_check_output(returncode, stdout, stderr, pkg_dir):
    if returncode < 0:
        return collections.Counter(), _with_stderr(f"signal={-returncode}", stderr)
    if returncode >= 128:
        return collections.Counter(), _with_stderr(f"exit={returncode}", stderr)
    try:
        data = json.loads(stdout)
    except ValueError as e:
        label = f"exit={returncode}:{type(e).__name__}" if returncode != 0 else type(e).__name__
        return collections.Counter(), _with_stderr(label, stderr)
    if not isinstance(data, dict):
        label = f"exit={returncode}:invalid-json" if returncode != 0 else "invalid-json"
        return collections.Counter(), _with_stderr(label, stderr)
    raw_ds = data.get("diagnostics")
    if not isinstance(raw_ds, list):
        err_val = data.get("error")
        if isinstance(err_val, str) and err_val.strip():
            err = err_val.strip().splitlines()[0][:80]
            return collections.Counter(), f"exit={returncode}: {err}" if returncode != 0 else f"error: {err}"
        label = f"exit={returncode}:missing-diagnostics" if returncode != 0 else "missing-diagnostics"
        return collections.Counter(), _with_stderr(label, stderr)
    if any(not isinstance(x, dict) for x in raw_ds):
        label = f"exit={returncode}:invalid-diagnostics" if returncode != 0 else "invalid-diagnostics"
        return collections.Counter(), _with_stderr(label, stderr)
    if returncode != 0 and not raw_ds:
        return collections.Counter(), _with_stderr(f"exit={returncode}", stderr)
    if data.get("ok") is False and not raw_ds:
        return collections.Counter(), _with_stderr("ok=false", stderr)
    return (
        collections.Counter(
            (
                x.get("code"),
                os.path.relpath(x.get("file") or pkg_dir, pkg_dir)
                if os.path.isabs(x.get("file") or "")
                else x.get("file"),
                x.get("line"),
            )
            for x in raw_ds
        ),
        None,
    )


def discover_packages(repos):
    pkgs = []
    for r in repos:
        for d, ds, fs in os.walk(os.path.abspath(r)):
            ds[:] = [x for x in ds if x not in (".git", "node_modules")]
            if "pion.toml" in fs:
                with open(f"{d}/pion.toml", errors="replace") as f:
                    if "[package]" in f.read():
                        pkgs.append((r, d))
    return pkgs


def check_package(pionc_path, pkg_dir, src_dir, view, cache_dir, timeout=120):
    env = dict(
        os.environ,
        PION_CACHE_DIR=cache_dir,
        PION_CACHE_MAX_MB="1500",
        PION_SRC=os.path.abspath(src_dir),
    )
    try:
        p = subprocess.run(
            [pionc_path, "check", "--json", *view, "--offline", "--jobs", "1", pkg_dir],
            env=env,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        return collections.Counter(), "TimeoutExpired"
    except OSError as e:
        return collections.Counter(), f"OSError: {e.strerror}" if e.strerror else "OSError"
    return parse_check_output(p.returncode, p.stdout, p.stderr, pkg_dir)


def summarize(got):
    rows, no_res, diff_lines = collections.defaultdict(collections.Counter), [], []
    for (r, d), m in got.items():
        old_c, old_err = m["old"]
        new_c, new_err = m["new"]
        s = rows[r]
        s["n"] += 1
        if old_err or new_err:
            s["none"] += 1
            no_res.append(
                f"! NO_RESULT  {os.path.relpath(d, r)}  "
                f"old={old_err or 'ok'}  new={new_err or 'ok'}"
            )
            continue
        add, gone = new_c - old_c, old_c - new_c
        s["ok"] += not old_c and not new_c
        s["both_bad"] += bool(old_c) and bool(new_c)
        s["add"] += sum(add.values())
        s["gone"] += sum(gone.values())
        diff_lines += [
            f"{sign} {k[0]}  {os.path.relpath(d, r)}/{k[1]}:{k[2]}  x{n}"
            for sign, c in (("+", add), ("-", gone))
            for k, n in c.items()
        ]
    if any(s["add"] for s in rows.values()):
        rc = 1
    elif any(s["none"] for s in rows.values()):
        rc = 2
    else:
        rc = 0
    return rows, no_res + diff_lines, rc


def main(argv=None):
    ap = argparse.ArgumentParser(description="Diff pionc check diagnostics across repos.")
    for x in ("--old", "--new", "--src"):
        ap.add_argument(x, required=True)
    ap.add_argument("--no-tests", action="store_true")
    ap.add_argument("-j", type=int, default=10)
    ap.add_argument("repos", nargs="+")
    a = ap.parse_args(argv)
    pionc = {"old": os.path.abspath(a.old), "new": os.path.abspath(a.new)}
    view = [] if a.no_tests else ["--include-tests"]
    pkgs = discover_packages(a.repos)

    t0, got = time.time(), collections.defaultdict(dict)
    with tempfile.TemporaryDirectory(prefix="eco-diff-") as tmp, cf.ThreadPoolExecutor(a.j) as ex:
        jobs = [(v, r, d) for r, d in pkgs for v in ("old", "new")]
        results = ex.map(
            lambda job: (
                job[0],
                job[1],
                job[2],
                check_package(pionc[job[0]], job[2], a.src, view, f"{tmp}/{job[0]}"),
            ),
            jobs,
        )
        for v, r, d, res in results:
            got[(r, d)][v] = res

    rows, lines, rc = summarize(got)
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
    return rc


if __name__ == "__main__":
    sys.exit(main())
