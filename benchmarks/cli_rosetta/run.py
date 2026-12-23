#!/usr/bin/env python3
"""Builds every relman-min implementation and reference program, checks the
implementations against SPEC.md (check.py) and measures them.

    python3 benchmarks/cli_rosetta/run.py --pionc <pionc> [--only a,b] [--runs 1000] [--out results.json]

Needs on PATH (or in the environment): cargo (CARGO), go, zig (ZIG), cc with
libcurl headers. A missing toolchain skips its rows and says so. Every
implementation is built from a scratch copy of its sources (the tree under
test is never written to), with its build cache in a temporary directory:
"cold" starts from an empty build cache with dependencies already
downloaded. Then rebuilds after a one-line edit, each from the original
built into that cache: "edit" changes the program name in the line
`--version` prints, a string literal in the source of every implementation
(the new binary must exit 0 printing `relman-mini 0.1.0`); "comment" appends
a comment line to the main source; for the Pion programs, also the version
line of pion.toml alone (reported apart). The JSON records which compiler,
which sources and which binaries were measured.
"""
import hashlib
import argparse
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
import check  # noqa: E402

# Output is UTF-8 whatever the locale says (a Windows console or pipe
# defaults to cp1252, and a caller decodes this output as UTF-8).
sys.stdout.reconfigure(encoding="utf-8")
sys.stderr.reconfigure(encoding="utf-8")

LINUX = platform.system() == "Linux"
CARGO = os.environ.get("CARGO") or shutil.which("cargo") or os.path.expanduser("~/.cargo/bin/cargo")
ZIG = os.environ.get("ZIG") or shutil.which("zig") or "zig"
RUST_SIZE = "opt-level=z, lto, codegen-units=1, panic=abort, strip"
GO_FLAGS = ["-trimpath", "-ldflags=-s -w"]


def sh(cmd, env=None, cwd=None):
    e = dict(os.environ)
    e.update(env or {})
    t0 = time.time()
    p = subprocess.run(cmd, env=e, cwd=cwd, capture_output=True, text=True, encoding="utf-8")
    if p.returncode != 0:
        raise RuntimeError("%s failed:\n%s%s" % (" ".join(cmd), p.stdout[-2000:], p.stderr[-2000:]))
    return time.time() - t0, p.stdout


class Build:
    """How to build one program: `build(out, cache)` returns the path."""

    def __init__(self, name, lang, src_dir, main_file, kind, deps_fn=None, sources=None, edit=None, manifest_edit=None):
        self.name, self.lang, self.src_dir, self.main_file, self.kind = name, lang, src_dir, main_file, kind
        self.deps_fn = deps_fn
        self.sources = sources or [main_file]
        # (file, old, new): the one-line change of the version `--version` prints
        self.edit = edit
        self.manifest_edit = manifest_edit


def pion_build(pionc, src):
    def go(out, cache, git_cache):
        return sh([pionc, "build", "--release", "--strip", "-o", out, src], env={"PION_CACHE_DIR": cache, "PION_GIT_CACHE_DIR": git_cache})
    return go


def cargo_build(src):
    def go(out, cache, _git):
        t, _ = sh([CARGO, "build", "--release", "--locked", "-q"], env={"CARGO_TARGET_DIR": cache}, cwd=src)
        name = re.search(r'^name = "([^"]+)"', open(os.path.join(src, "Cargo.toml"), encoding="utf-8").read(), re.M).group(1)
        shutil.copy(os.path.join(cache, "release", name), out)
        return t, ""
    return go


def go_build(src):
    def go(out, cache, _git):
        return sh(["go", "build"] + GO_FLAGS + ["-o", out, "."], env={"GOCACHE": cache, "GOFLAGS": "-mod=mod"}, cwd=src)
    return go


def zig_build(file):
    def go(out, cache, _git):
        return sh([ZIG, "build-exe", "-OReleaseSmall", "-fstrip", file, "-femit-bin=" + out, "--cache-dir", cache, "--global-cache-dir", cache])
    return go


def cc_build(file, libs):
    def go(out, cache, _git):
        # (the strip is part of the build, as in the other languages' commands)
        t, o = sh(["cc", "-Os", "-o", out, file] + libs)
        ts, _ = sh(["strip", out])
        return t + ts, o
    return go


def builder_for(imp, src, at, pionc):
    """How to build `imp` from its sources copied to `src` (`at` maps a path
    under the original source directory to the copy)."""
    if imp.lang == "pion":
        return pion_build(pionc, src)
    if imp.lang == "rust":
        return cargo_build(src)
    if imp.lang == "go":
        return go_build(src)
    if imp.lang == "zig":
        return zig_build(at(imp.main_file))
    return cc_build(at(imp.main_file), ["-lcurl"])


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def sources_commit():
    """The commit of the sources measured: this directory and
    examples/relman-min, "-dirty" when either differs from it."""
    c = [git_commit(HERE), git_commit(os.path.join(ROOT, "examples", "relman-min"))]
    if None in c:
        return None
    base = c[0].replace("-dirty", "")
    return base + ("-dirty" if any(x.endswith("-dirty") for x in c) else "")


def git_commit(path):
    """The commit of the repository holding `path`, + "-dirty" when the
    files under `path` differ from it; None outside a repository."""
    d = path if os.path.isdir(path) else os.path.dirname(path)
    try:
        c = subprocess.run(["git", "-C", d, "rev-parse", "HEAD"], capture_output=True, text=True, encoding="utf-8")
        if c.returncode != 0:
            return None
        st = subprocess.run(["git", "-C", d, "status", "--porcelain", "--", "."], capture_output=True, text=True, encoding="utf-8")
        return c.stdout.strip() + ("-dirty" if st.stdout.strip() else "")
    except OSError:
        return None


def rebuild_after(build, edit, out, cache, git_cache):
    """Applies `edit` = (file, old, new) once to the file (in the scratch copy
    of the sources), rebuilds into `out`, puts the file back and rebuilds the
    original, so the next edit starts from the same built state: the
    edited rebuild's seconds."""
    f, old, new = edit
    original = open(f, encoding="utf-8").read()
    if original.count(old) != 1:
        raise RuntimeError("edit: %r is not in %s exactly once" % (old, f))
    try:
        open(f, "w", encoding="utf-8").write(original.replace(old, new))
        t, _ = build(out, cache, git_cache)
    finally:
        open(f, "w", encoding="utf-8").write(original)
    build(out + ".orig", cache, git_cache)
    return t


def run_version(path, want):
    """`path --version` must exit 0 and print exactly `want`."""
    p = subprocess.run([path, "--version"], capture_output=True)
    if p.returncode != 0 or p.stdout != want:
        raise RuntimeError("--version exited %d and printed %r, want %r" % (p.returncode, p.stdout[:100], want))


def loc(paths):
    """Source lines as SPEC.md counts them: not blank, not only a comment
    (`//`, `///`, `/* ... */`, a `#!` first line)."""
    n = 0
    for p in paths:
        block = False
        for no, line in enumerate(open(p, encoding="utf-8")):
            s = line.strip()
            if block:
                if "*/" in s:
                    block = False
                continue
            if not s or s.startswith("//") or (no == 0 and s.startswith("#!")):
                continue
            if s.startswith("/*"):
                block = "*/" not in s
                continue
            n += 1
    return n


def deps_pion(pionc, src):
    """Third-party packages, as for every language: `direct` counts the
    entries of `[dependencies]` that are not `std = true`, `total` the
    registry / git packages of the resolved graph. Standard-library packages
    ship with the compiler, like Go's or Rust's std, and are only reported
    (`std_packages`)."""
    def go():
        toml = open(os.path.join(src, "pion.toml"), encoding="utf-8").read()
        m = re.search(r"^\[dependencies\]\s*$(.*?)(?=^\[|\Z)", toml, re.M | re.S)
        entries = re.findall(r"^\w+\s*=\s*\{(.*)\}\s*$", m.group(1) if m else "", re.M)
        direct = len([e for e in entries if not re.search(r"\bstd\s*=\s*true\b", e)])
        _, out = sh([pionc, "fetch", "--json", src])
        root = re.search(r'^name\s*=\s*"([^"]+)"', toml, re.M).group(1)
        pkgs = [p for p in json.loads(out)["packages"] if not (p["source"] == "path" and p.get("name") == root)]
        total = len([p for p in pkgs if p["source"] != "std"])
        std = len([p for p in pkgs if p["source"] == "std"])
        return {"direct": direct, "total": total, "std_packages": std}
    return go


def deps_cargo(src):
    def go():
        _, out = sh([CARGO, "tree", "--prefix", "none", "-e", "normal", "--locked"], cwd=src)
        names = {l.split(" ")[0] for l in out.splitlines() if l.strip()}
        _, direct = sh([CARGO, "tree", "--prefix", "none", "-e", "normal", "--depth", "1", "--locked"], cwd=src)
        return {"direct": len([l for l in direct.splitlines() if l.strip()]) - 1, "total": len(names) - 1}
    return go


def deps_go(src):
    def go():
        _, out = sh(["go", "list", "-m", "all"], env={"GOFLAGS": "-mod=mod"}, cwd=src)
        mods = [l for l in out.splitlines() if l.strip()][1:]
        direct = len([l for l in open(os.path.join(src, "go.mod"), encoding="utf-8") if l.strip().startswith(("require github", "\tgithub")) and "// indirect" not in l])
        return {"direct": direct, "total": len(mods)}
    return go


def dyn_deps(path):
    if LINUX:
        _, out = sh(["readelf", "-d", path])
        needed = re.findall(r"\(NEEDED\).*\[(.*)\]", out)
        _, ver = sh(["readelf", "-V", "-W", path])
        glibc = sorted(set(re.findall(r"GLIBC_([0-9.]+)", ver)), key=lambda v: [int(x) for x in v.split(".")])
        return {"needed": needed, "glibc_floor": glibc[-1] if glibc else None}
    _, out = sh(["otool", "-L", path])
    return {"needed": [l.strip().split(" ")[0] for l in out.splitlines()[1:]]}


def strace_calls(path, args):
    if not LINUX or not shutil.which("strace"):
        return None
    f = tempfile.mktemp()
    subprocess.run(["strace", "-f", "-c", "-o", f, path] + args, capture_output=True)
    m = re.search(r"\s(\d+)\s+(\d+)?\s*total", open(f, encoding="utf-8").read())
    os.remove(f)
    return int(m.group(1)) if m else None


def launch(launcher, n, path, args):
    _, out = sh([launcher, str(n), path] + args)
    mean, mn, rss, med, med_us = out.split()
    return {"mean_us": float(mean), "median_us": float(med_us), "min_us": float(mn), "max_rss_kib": int(rss), "median_rss_kib": int(med)}


DOWNLOAD_RUNS = 5
# The cross-language edit: the program name in the line `--version` prints,
# a string literal in the source of every implementation.
EDITED_OUTPUT = b"relman-mini 0.1.0\n"
# Pion only, reported apart: the version line of pion.toml, which the Pion
# programs print through `pkg_version()`.
MANIFEST_EDITED_OUTPUT = b"relman-min 0.1.1\n"


def download_runs(launcher, path, base, big):
    """The 100 MiB download, DOWNLOAD_RUNS times: median time and median peak
    RSS (each run's values kept too). Every run must leave the whole file."""
    secs, rss = [], []
    for _ in range(DOWNLOAD_RUNS):
        d = launch(launcher, 1, path, ["download", base + "/big/104857600", "-o", big])
        if not (os.path.exists(big) and os.path.getsize(big) == 104857600):
            raise RuntimeError("download: the file is not 104857600 bytes")
        os.remove(big)
        secs.append(round(d["mean_us"] / 1e6, 3))
        rss.append(d["max_rss_kib"])
    mid = DOWNLOAD_RUNS // 2
    return {"runs": DOWNLOAD_RUNS, "seconds": sorted(secs)[mid], "rss_kib": sorted(rss)[mid],
            "seconds_all": secs, "rss_kib_all": rss, "ok": True}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pionc", required=True)
    ap.add_argument("--only", default="")
    ap.add_argument("--runs", type=int, default=1000)
    ap.add_argument("--out", default=os.path.join(tempfile.gettempdir(), "cli_rosetta.json"))
    ap.add_argument("--source-commit", default="", help="the commit of these sources (default: the repository holding them)")
    ap.add_argument("--compiler-commit", default="", help="the commit pionc was built from (default: the repository holding it)")
    ap.add_argument("--git-cache", default=os.path.join(os.environ.get("PION_CACHE_DIR", os.path.expanduser("~/.cache/pion")), "git"))
    a = ap.parse_args()
    pionc = os.path.abspath(a.pionc)
    ref = os.path.join(HERE, "ref")
    PION_V0, PION_V1 = '\nversion = "0.1.0"\n', '\nversion = "0.1.1"\n'
    impls = [
        Build("pion (cli 0.3.1)", "pion", os.path.join(ROOT, "examples/relman-min"), os.path.join(ROOT, "examples/relman-min/src/main.pion"), "impl",
              edit=(os.path.join(ROOT, "examples/relman-min/src/main.pion"), 'cli::Command::new("relman-min")', 'cli::Command::new("relman-mini")'),
              manifest_edit=(os.path.join(ROOT, "examples/relman-min/pion.toml"), PION_V0, PION_V1)),
        Build("pion (hand-written args)", "pion", os.path.join(HERE, "pion_noargs"), os.path.join(HERE, "pion_noargs/src/main.pion"), "impl",
              edit=(os.path.join(HERE, "pion_noargs/src/main.pion"), 'out(w, "relman-min " + VERSION', 'out(w, "relman-mini " + VERSION'),
              manifest_edit=(os.path.join(HERE, "pion_noargs/pion.toml"), PION_V0, PION_V1)),
        Build("pion (cli_lex)", "pion", os.path.join(HERE, "pion_lex"), os.path.join(HERE, "pion_lex/src/main.pion"), "impl",
              edit=(os.path.join(HERE, "pion_lex/src/main.pion"), 'out(w, "relman-min " + VERSION', 'out(w, "relman-mini " + VERSION'),
              manifest_edit=(os.path.join(HERE, "pion_lex/pion.toml"), PION_V0, PION_V1)),
        Build("pion (size first: cli_lex + fetch::minimal)", "pion", os.path.join(HERE, "pion_small"), os.path.join(HERE, "pion_small/src/main.pion"), "impl",
              edit=(os.path.join(HERE, "pion_small/src/main.pion"), 'out(w, "relman-min " + VERSION', 'out(w, "relman-mini " + VERSION'),
              manifest_edit=(os.path.join(HERE, "pion_small/pion.toml"), PION_V0, PION_V1)),
        Build("pion (argp)", "pion", os.path.join(HERE, "pion_argp"), os.path.join(HERE, "pion_argp/src/main.pion"), "impl",
              edit=(os.path.join(HERE, "pion_argp/src/main.pion"), 'argp::build("relman-min")', 'argp::build("relman-mini")'),
              manifest_edit=(os.path.join(HERE, "pion_argp/pion.toml"), PION_V0, PION_V1)),
        Build("rust clap + ureq", "rust", os.path.join(HERE, "rust_clap"), os.path.join(HERE, "rust_clap/src/main.rs"), "impl",
              edit=(os.path.join(HERE, "rust_clap/src/main.rs"), 'name = "relman-min", version', 'name = "relman-mini", version')),
        Build("rust lexopt + minreq", "rust", os.path.join(HERE, "rust_lexopt"), os.path.join(HERE, "rust_lexopt/src/main.rs"), "impl",
              edit=(os.path.join(HERE, "rust_lexopt/src/main.rs"), 'println!("relman-min 0.1.0")', 'println!("relman-mini 0.1.0")')),
        Build("go cobra + net/http", "go", os.path.join(HERE, "go_cobra"), os.path.join(HERE, "go_cobra/main.go"), "impl", sources=[os.path.join(HERE, "go_cobra/main.go"), os.path.join(HERE, "go_cobra/common.go")],
              edit=(os.path.join(HERE, "go_cobra/main.go"), 'SetVersionTemplate("relman-min ', 'SetVersionTemplate("relman-mini ')),
        Build("go flag + net/http", "go", os.path.join(HERE, "go_flag"), os.path.join(HERE, "go_flag/main.go"), "impl", sources=[os.path.join(HERE, "go_flag/main.go"), os.path.join(HERE, "go_flag/common.go")],
              edit=(os.path.join(HERE, "go_flag/main.go"), 'fmt.Println("relman-min 0.1.0")', 'fmt.Println("relman-mini 0.1.0")')),
        Build("zig std", "zig", os.path.join(HERE, "zig"), os.path.join(HERE, "zig/main.zig"), "impl",
              edit=(os.path.join(HERE, "zig/main.zig"), '"relman-min 0.1.0\\n"', '"relman-mini 0.1.0\\n"')),
        Build("c getopt + libcurl", "c", os.path.join(HERE, "c"), os.path.join(HERE, "c/relman_min.c"), "impl",
              edit=(os.path.join(HERE, "c/relman_min.c"), 'puts("relman-min 0.1.0")', 'puts("relman-mini 0.1.0")')),
    ]
    refs = [
        ("pion", "hello", pion_build(pionc, os.path.join(ref, "pion_hello"))),
        ("pion", "hello + args (cli 0.3.1)", pion_build(pionc, os.path.join(ref, "pion_args"))),
        ("pion", "hello + https (std/fetch)", pion_build(pionc, os.path.join(ref, "pion_https"))),
        ("rust", "hello", cargo_build(os.path.join(ref, "rust_hello"))),
        ("rust", "hello + args (clap)", cargo_build(os.path.join(ref, "rust_clap"))),
        ("rust", "hello + args (lexopt)", cargo_build(os.path.join(ref, "rust_lexopt"))),
        ("rust", "hello + https (ureq, rustls)", cargo_build(os.path.join(ref, "rust_ureq"))),
        ("rust", "hello + https (minreq, native-tls)", cargo_build(os.path.join(ref, "rust_minreq"))),
        ("go", "hello", go_build(os.path.join(ref, "go_hello"))),
        ("go", "hello + args (cobra)", go_build(os.path.join(ref, "go_cobra"))),
        ("go", "hello + args (flag)", go_build(os.path.join(ref, "go_flag"))),
        ("go", "hello + https (net/http)", go_build(os.path.join(ref, "go_http"))),
        ("zig", "hello", zig_build(os.path.join(ref, "zig/hello.zig"))),
        ("zig", "hello + args (std)", zig_build(os.path.join(ref, "zig/args.zig"))),
        ("zig", "hello + https (std.http)", zig_build(os.path.join(ref, "zig/https.zig"))),
        ("c", "hello", cc_build(os.path.join(ref, "c/hello.c"), [])),
        ("c", "hello + args (getopt_long)", cc_build(os.path.join(ref, "c/args.c"), [])),
        ("c", "hello + https (libcurl)", cc_build(os.path.join(ref, "c/https.c"), ["-lcurl"])),
    ]
    by = {b.name: b for b in impls}
    deps = {
        "pion (cli 0.3.1)": deps_pion(pionc, by["pion (cli 0.3.1)"].src_dir),
        "pion (hand-written args)": deps_pion(pionc, by["pion (hand-written args)"].src_dir),
        "pion (cli_lex)": deps_pion(pionc, os.path.join(HERE, "pion_lex")),
        "pion (size first: cli_lex + fetch::minimal)": deps_pion(pionc, os.path.join(HERE, "pion_small")),
        "pion (argp)": deps_pion(pionc, os.path.join(HERE, "pion_argp")),
        "rust clap + ureq": deps_cargo(by["rust clap + ureq"].src_dir),
        "rust lexopt + minreq": deps_cargo(by["rust lexopt + minreq"].src_dir),
        "go cobra + net/http": deps_go(by["go cobra + net/http"].src_dir),
        "go flag + net/http": deps_go(by["go flag + net/http"].src_dir),
        "zig std": lambda: {"direct": 0, "total": 0},
        "c getopt + libcurl": lambda: {"direct": 1, "total": 1, "note": "libcurl (system, dynamic)"},
    }
    only = [s for s in a.only.split(",") if s]
    work = tempfile.mkdtemp(prefix="cli-rosetta-")
    launcher = os.path.join(work, "launch")
    sh(["cc", "-O2", "-o", launcher, os.path.join(HERE, "launch.c")])
    # Self-test: a run that fails must fail the measurement, never be a sample.
    try:
        launch(launcher, 1, shutil.which("false") or "/usr/bin/false", [])
        raise SystemExit("run.py: the launcher counted a failing run as a sample")
    except RuntimeError:
        pass
    srv, base = check.start_server()
    pv = subprocess.run([pionc, "--version"], capture_output=True, text=True, encoding="utf-8").stdout.strip()
    results = {"machine": {"system": platform.system(), "machine": platform.machine(), "node": "redacted", "cpus": os.cpu_count()},
               "date": time.strftime("%Y-%m-%d"), "impls": {}, "refs": {}, "ref_start": {},
               "identity": {"compiler": {"version": pv, "sha256": sha256(pionc), "commit": a.compiler_commit or git_commit(pionc)},
                            "sources": a.source_commit or sources_commit()}}
    try:
        for lang, name, b in refs:
            if only and lang not in only:
                continue
            out = os.path.join(work, re.sub(r"\W+", "_", lang + name))
            try:
                b(out, os.path.join(work, "cache-ref-" + lang), a.git_cache)
                results["refs"]["%s: %s" % (lang, name)] = os.path.getsize(out)
                if "https" not in name:  # those would GET example.com
                    results["ref_start"]["%s: %s" % (lang, name)] = launch(launcher, a.runs, out, [])
            except Exception as e:  # a missing toolchain or library
                results["refs"]["%s: %s" % (lang, name)] = "skipped: " + str(e).splitlines()[0][:200]
            print("ref", lang, name, results["refs"]["%s: %s" % (lang, name)], flush=True)
        for imp in impls:
            if only and imp.lang not in only:
                continue
            r = {}
            slug = re.sub(r"\W+", "_", imp.name)
            out = os.path.join(work, slug)
            cache = os.path.join(work, "cache-" + slug)
            # Builds and edits run on a scratch copy of the sources: the tree
            # under test is never written to.
            src = os.path.join(work, "src-" + slug)
            shutil.copytree(imp.src_dir, src, ignore=shutil.ignore_patterns("target", ".zig-cache", "zig-out"))
            at = lambda path: os.path.join(src, os.path.relpath(path, imp.src_dir))
            build = builder_for(imp, src, at, pionc)
            try:
                t, _ = build(out, cache, a.git_cache)
            except Exception as e:
                results["impls"][imp.name] = {"skipped": str(e).splitlines()[0][:300]}
                print("skip", imp.name, e, flush=True)
                continue
            r["build_cold_s"] = round(t, 2)
            try:
                # Each edit starts from the original sources built into this
                # cache (rebuild_after builds the original again after it).
                run_version(out, b"relman-min 0.1.0\n")
                # The behaviour edit: the rebuilt binary must print the new name.
                f, old, new = imp.edit
                t = rebuild_after(build, (at(f), old, new), out + ".edit", cache, a.git_cache)
                run_version(out + ".edit", EDITED_OUTPUT)
                r["build_edit_s"] = round(t, 2)
                if imp.manifest_edit:
                    f, old, new = imp.manifest_edit
                    t = rebuild_after(build, (at(f), old, new), out + ".manifest", cache, a.git_cache)
                    run_version(out + ".manifest", MANIFEST_EDITED_OUTPUT)
                    r["build_manifest_edit_s"] = round(t, 2)
                # The comment edit (a separate column).
                original = open(at(imp.main_file), encoding="utf-8").read()
                t = rebuild_after(build, (at(imp.main_file), original, original + "\n// edit\n"), out + ".comment", cache, a.git_cache)
                run_version(out + ".comment", b"relman-min 0.1.0\n")
                r["build_comment_s"] = round(t, 2)
            except Exception as e:
                r["check"] = ["edit rebuild failed: " + str(e).splitlines()[0][:300]]
                results["impls"][imp.name] = r
                print(imp.name, "edit rebuild failed", e, flush=True)
                continue
            r["size"] = os.path.getsize(out)
            r["sha256"] = sha256(out)
            fails = check.check(out, base)
            r["check"] = "ok" if not fails else fails
            if fails:
                # A program that fails the behaviour check is not measured.
                results["impls"][imp.name] = r
                print(imp.name, "check failed, not measured", json.dumps(fails), flush=True)
                continue
            r["loc"] = loc(imp.sources)
            try:
                r["deps"] = deps[imp.name]()
            except Exception as e:
                r["deps"] = "error: " + str(e)[:200]
            r["dynamic"] = dyn_deps(out)
            big = os.path.join(work, "big.bin")
            try:
                # launch fails the whole measurement when any run exits non-zero.
                r["start_version"] = launch(launcher, a.runs, out, ["--version"])
                r["start_help"] = launch(launcher, a.runs, out, ["--help"])
                r["syscalls_version"] = strace_calls(out, ["--version"])
                r["download_100mib"] = download_runs(launcher, out, base, big)
            except RuntimeError as e:
                r["check"] = ["measurement failed: " + str(e).splitlines()[0][:300]]
            finally:
                if os.path.exists(big):
                    os.remove(big)
            results["impls"][imp.name] = r
            print(imp.name, json.dumps(r), flush=True)
    finally:
        srv.shutdown()
        shutil.rmtree(work, ignore_errors=True)
    with open(a.out, "w", encoding="utf-8") as f:
        json.dump(results, f, indent=1)
        f.write("\n")
    subprocess.run(
        [sys.executable, os.path.join(ROOT, "scripts", "bench-tables.py"), "--stamp-hashes", a.out, "--suite", "cli_rosetta"],
        check=True,
    )
    print("wrote", a.out)


if __name__ == "__main__":
    main()
