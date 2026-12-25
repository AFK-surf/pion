#!/usr/bin/env python3
"""How much a body edit of a random function rebuilds.

Builds a copy of a project cold, then edits the body of one function at a
time, builds, and puts the function back. Every edit is built from a copy of
the same warm cache, so none pays for what the ones before it left there. It
prints the edits after which the compiler checked or compiled a whole package
again, and the median cost of the others. The same seed draws the same
functions, so two compilers can be compared on them.

    python3 scripts/sample-edits.py --pionc out/pionc2 --count 30 --seed 1 \\
        PROJECT -- compiler/src/core compiler/src/cli

What follows `--` is given to `pionc build --release --jobs 1`, relative to
PROJECT. `--from DIR` (repeatable) draws from other directories than the ones
built. A path dependency outside PROJECT must be absolute, since a copy is
built. PION_SRC, PION_QBE, PION_RT_LIB and PION_GIT_CACHE_DIR are passed on;
the build cache is a new one.

A package counts as rebuilt whole when it has several files and more than half
its units were made again, or, where the compiler does not say how many it
made, when the manifest build missed it in the cache, or the build of its
sources read the bodies of more than half its files.

The cost is instructions: `perf stat` on Linux, which includes the QBE
processes; `/usr/bin/time -l` on macOS, which leaves them out. Compare numbers
of one system only. Without a counter it is CPU time. Not a CI check: it takes
two builds per function.
"""
import argparse
import json
import os
import random
import re
import resource
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

FN = r"^(?:pub )?fn (%s)\([^{\n]*\) -> [^{\n]*\{\n"
MISS = re.compile(r"^\[cas(?:-wasm)?\] pkg=(\S+) MISS", re.M)
UNITS = re.compile(r"^\[cas\] units=(\S+) made=(\d+)/(\d+)", re.M)
CHECKED = re.compile(r"^\[cas\] checked=(\S+) files=(\d+)/(\d+)", re.M)


def is_source(name):
    return name.endswith(".pion") and "_test" not in name


def functions(project, dirs):
    found = []
    for top in dirs:
        for folder, subdirs, names in os.walk(os.path.join(project, top)):
            subdirs.sort()
            for name in sorted(filter(is_source, names)):
                path = os.path.join(folder, name)
                with open(path, encoding="utf-8") as f:
                    text = f.read()
                rel = os.path.relpath(path, project)
                found += [(rel, m.group(1)) for m in re.finditer(FN % r"\w+", text, re.M) if m.group(1) != "main"]
    return sorted(set(found))


def counter():
    """The command that counts instructions, and how to read its answer."""
    if sys.platform == "darwin":
        return ["/usr/bin/time", "-l"], re.compile(r"(\d+)\s+instructions retired")
    perf = ["perf", "stat", "-x,", "-e", "instructions:u"]
    read = re.compile(r"^(\d+),[^,]*,instructions", re.M)
    if shutil.which("perf") and read.search(subprocess.run(perf + ["true"], capture_output=True, text=True).stderr):
        return perf, read
    return [], None


class Builder:
    def __init__(self, pionc, project, work, args):
        self.report = os.path.join(work, "diag.json")
        self.prefix, self.read = counter()
        self.unit = "M instructions" if self.read else "ms CPU"
        self.command = [*self.prefix, pionc, "build", "--release", "--jobs", "1", "--diag-compile=" + self.report,
                        "-o", os.path.join(work, "out"), *args]
        self.project = project
        self.cache = os.path.join(work, "cas")
        self.warm = os.path.join(work, "warm")
        self.env = dict(os.environ, PION_CACHE_DIR=self.cache, PION_CAS_TRACE="1")

    def keep(self):
        """The cache as it is now is what `rewind` brings back."""
        os.rename(self.cache, self.warm)

    def rewind(self):
        """Back to the warm cache. Its copied files are new to the compiler, which
        hashes them again: a build of the unchanged project pays for that."""
        if os.path.exists(self.cache):
            shutil.rmtree(self.cache)
        clone = ["-Rpc"] if sys.platform == "darwin" else ["-a", "--reflink=auto"]
        if subprocess.run(["cp", *clone, self.warm, self.cache], capture_output=True).returncode:
            # Not a volume that can clone.
            shutil.rmtree(self.cache, ignore_errors=True)
            subprocess.run(["cp", "-Rp", self.warm, self.cache], check=True)
        same = self.build()
        if isinstance(same, str):
            sys.exit("the unchanged project does not build from the copied cache:\n" + same)

    def build(self):
        """(cost, packages missed, packages rebuilt whole, units made), or the error text of a failed build."""
        time.sleep(2)  # a file written in the last moments is read again: keep that out of the cost
        if os.path.exists(self.report):
            os.remove(self.report)
        before = resource.getrusage(resource.RUSAGE_CHILDREN)
        done = subprocess.run(self.command, cwd=self.project, env=self.env, capture_output=True, text=True)
        after = resource.getrusage(resource.RUSAGE_CHILDREN)
        if done.returncode:
            return (done.stdout + done.stderr)[-1500:]
        if self.read:
            cost = int(self.read.search(done.stderr).group(1)) / 1e6
        else:
            cost = (after.ru_utime + after.ru_stime - before.ru_utime - before.ru_stime) * 1e3
        units = UNITS.findall(done.stderr)
        missed = set(MISS.findall(done.stderr)) - {name for name, _, _ in units}
        whole = {name for name, some, of in CHECKED.findall(done.stderr) if int(of) > 1 and int(some) * 2 > int(of)}
        whole |= {name for name, some, of in units if int(some) * 2 > int(of)}
        with open(self.report, encoding="utf-8") as f:
            cas = json.load(f)["cas"]
        if not whole and cas["scope"] == "native_units" and cas["hit"] + cas["miss"] > 1 and cas["miss"] > cas["hit"]:
            whole.add("the package built")
        return cost, missed, whole, [f"{name} {some}/{of}" for name, some, of in units]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--pionc", required=True)
    ap.add_argument("--count", type=int, default=30)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--from", dest="dirs", action="append", metavar="DIR")
    ap.add_argument("project")
    ap.add_argument("build", nargs="+")
    a = ap.parse_args()
    dirs = a.dirs or [p for p in a.build if os.path.isdir(os.path.join(a.project, p))]
    every = functions(a.project, dirs)
    if len(every) < a.count:
        sys.exit(f"only {len(every)} functions in {dirs}")
    sample = random.Random(a.seed).sample(every, a.count)
    with tempfile.TemporaryDirectory(prefix="sample-edits-") as work:
        project = os.path.join(work, "project")
        shutil.copytree(a.project, project, symlinks=True, ignore=shutil.ignore_patterns(".git"))
        b = Builder(os.path.abspath(a.pionc), project, work, a.build)
        cold = b.build()
        if isinstance(cold, str):
            sys.exit("the project does not build:\n" + cold)
        b.build()
        same = b.build()
        b.keep()
        print(f"{len(every)} functions, seed {a.seed}; cold {cold[0]:.0f}, unchanged {same[0]:.0f} {b.unit}", flush=True)
        whole, rest, failed = [], [], []
        for path, name in sample:
            b.rewind()
            full = os.path.join(project, path)
            with open(full, encoding="utf-8") as f:
                text = f.read()
            at = re.search(FN % name, text, re.M).end()
            with open(full, "w", encoding="utf-8") as f:
                f.write(text[:at] + "  let sample_edit_ = 1\n  let _ = sample_edit_\n" + text[at:])
            got = b.build()
            with open(full, "w", encoding="utf-8") as f:
                f.write(text)
            where = f"{path} {name}"
            if isinstance(got, str):
                failed.append(where)
                print(f"  FAILED  {where}\n{got}", flush=True)
                continue
            cost, missed, packages, units = got
            # A manifest build compiles a package it missed as one piece.
            if missed and sum(map(is_source, os.listdir(os.path.dirname(full)))) > 1:
                packages |= missed
            (whole if packages else rest).append((cost, where))
            made = "  units " + ", ".join(sorted(units)) if units else ""
            print(f"  {cost:8.0f}  {where}{made}" + ("  WHOLE " + " ".join(sorted(packages)) if packages else ""), flush=True)
        print(f"whole package again: {len(whole)} of {len(sample)}")
        for cost, where in sorted(whole, reverse=True):
            print(f"  {cost:8.0f}  {where}")
        if rest:
            print(f"the other {len(rest)}: median {statistics.median(c for c, _ in rest):.0f}, "
                  f"most {max(rest)[0]:.0f} {b.unit}")
        if failed:
            sys.exit(f"{len(failed)} edits did not build")


if __name__ == "__main__":
    main()
