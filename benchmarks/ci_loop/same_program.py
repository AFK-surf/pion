#!/usr/bin/env python3
"""Group X: is the fast build the same work?  For each library of group A, the small programs its
package ships in `bench/` (one in Pion, the same one in Rust on the library it was ported from):

  * build them from clean in each build mode of each toolchain (wall seconds, bytes of products),
  * run every artifact on the same input (identical stdout required, each run >= 100 ms),
  * replay the package's own differential audit against the upstream library, where it runs here.

So one row says both how long a toolchain takes to produce a program and how fast that very
program then runs.  Dependencies are downloaded beforehand and not timed.

  PIONC=<pionc> python3 benchmarks/ci_loop/same_program.py --pkgs <pion-packages checkout> --work <dir> --out <x.json> [--only a,b]
"""
import argparse
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import time

SPECS = [
    {"id": "semver", "against": "dtolnay/semver 1.0.28", "pion": {"pion_semver": "bench/pion_semver"},
     "rust": ("bench/rust_semver", {"rust_semver": "semver-bench-rust"}),
     "gen": [["python3", "{P}/bench/gen_data.py", "{W}/versions.txt", "{W}/reqs.txt", "20000", "2000", "{W}/req32.txt", "{W}/dirty.txt"]],
     "runs": [("parse 20,000 versions, sort them, print them; 40 times", "pion_semver", "rust_semver", "version {W}/versions.txt 40"),
              ("match 2,000 requirements against 500 versions; 25 times", "pion_semver", "rust_semver", "req {W}/reqs.txt {W}/versions.txt 500 25"),
              ("parse, match and print 20,000 requirements of 32 comparators; 4 times", "pion_semver", "rust_semver", "req32 {W}/req32.txt 1.5.5 4"),
              ("reject 100,000 invalid inputs with both parsers; 10 times", "pion_semver", "rust_semver", "dirty {W}/dirty.txt 10")]},
    {"id": "url", "against": "servo/rust-url 2.5.9", "pion": {"pion_url": "bench/pion_url", "pion_query": "bench/pion_query"},
     "rust": ("bench/rust", {"rust_url": "bench_url", "rust_query": "bench_query"}),
     "gen": [["python3", "{P}/bench/gen_data.py", "{W}"]],
     "runs": [("parse, join and serialize 100,000 mixed URLs; twice", "pion_url", "rust_url", "{W}/urls_100k.txt"),
              ("parse, change, sort and serialize 100,000 query strings; twice", "pion_query", "rust_query", "{W}/queries_100k.txt")]},
    {"id": "toml", "against": "toml-rs/toml 1.2.2", "pion": {"pion_toml": "bench/pion_bench"},
     "rust": ("bench/rust_bench", {"rust_toml": "toml_bench_rust"}), "go": ("bench/go_bench", "go_toml", "BurntSushi/toml"),
     "gen": [["python3", "{P}/bench/gen_data.py", "{W}/corpus.toml", "240"]],
     "runs": [("parse a 150 KB configuration file; 150 times", "pion_toml", "rust_toml", "{W}/corpus.toml 150")]},
    {"id": "csv", "against": "BurntSushi/rust-csv 1.4.0", "pion": {"pion_read": "bench/pion_read", "pion_write": "bench/pion_write"},
     "rust": ("bench/rust", {"rust_read": "bench_read", "rust_write": "bench_write"}),
     "gen": [["python3", "{P}/bench/gen_data.py", "{W}"]],
     "runs": [("read 200,000 mixed rows; twice", "pion_read", "rust_read", "{W}/mixed_200k.csv"),
              ("write 200,000 records; twice", "pion_write", "rust_write", "")]},
    {"id": "glob", "against": "BurntSushi/ripgrep globset 0.4", "pion": {"pion_glob": "bench/pion_glob"},
     "rust": ("bench/rust_globset", {"rust_globset": "glob-bench-rust"}),
     "gen": [["python3", "{P}/bench/gen_data.py", "{W}/paths.txt", "{W}/rules.txt", "50000"]],
     "runs": [("match 50,000 paths against a set of 80 rules; 20 times", "pion_glob", "rust_globset", "{W}/paths.txt {W}/rules.txt 20")]},
    {"id": "markdown", "against": "pulldown-cmark 0.13", "pion": {"pion_markdown": "bench/pion_bench"},
     "rust": ("bench/rust_bench", {"rust_markdown": "rust_markdown_bench"}),
     "gen": "markdown",
     "runs": [("render a 25 MB GitHub-flavoured Markdown file to HTML", "pion_markdown", "rust_markdown", "{W}/corpus_gfm.md gfm")]},
    {"id": "unicode_segment", "against": "unicode-segmentation 1.12.0", "pion": {"pion_segment": "bench/pion_bench"},
     "rust": ("bench/rust_bench", {"rust_segment": "unicode_segment_rust_bench"}),
     "gen": [["python3", "{P}/bench/gen_corpus.py", "{W}"]],
     "diff": ("diff {W}/diff_corpus.txt", "{W}/diff_corpus.txt"),
     "runs": [("graphemes, words and sentences of a multilingual text; 400 times", "pion_segment", "rust_segment", "bench {W}/bench_multilingual.txt 400"),
              ("graphemes, words and sentences of a technical text; 400 times", "pion_segment", "rust_segment", "bench {W}/bench_technical.txt 400")]},
]

# The three ways the Rust program is built.  The packages' bench crates ask for LTO in their
# release profile; "release" below is the plain `--release` an unconfigured crate gets.
RUST_MODES = [
    ("dev", [], {}, "cargo build (the profile `cargo test` uses by default)"),
    ("release", ["--release"], {"CARGO_PROFILE_RELEASE_LTO": "false", "CARGO_PROFILE_RELEASE_CODEGEN_UNITS": "16", "CARGO_PROFILE_RELEASE_OPT_LEVEL": "3"},
     "cargo build --release, default release profile"),
    ("release_lto", ["--release"], {}, "cargo build --release with the profile of the package's bench crate"),
]


def timed(cmd, cwd, env):
    t0 = time.perf_counter()
    p = subprocess.run(cmd, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    return time.perf_counter() - t0, p.returncode, p.stdout


def du(path):
    if not os.path.exists(path):
        return 0
    return int(subprocess.run(["du", "-sb", path], stdout=subprocess.PIPE, text=True).stdout.split()[0])


def load():
    return float(open("/proc/loadavg").read().split()[0])


def stats(samples):
    return {"median_s": round(statistics.median(samples), 4), "min_s": round(min(samples), 4), "max_s": round(max(samples), 4),
            "rounds": len(samples), "samples_s": [round(x, 4) for x in samples]}


def must(cmd, cwd, env, what):
    dt, rc, out = timed(cmd, cwd, env)
    if rc != 0:
        raise RuntimeError(f"{what} failed rc={rc}: {out[-1500:]}")
    return dt, out


def gen_markdown(pkg_dir, work):
    # The corpus of the package's run_bench.sh (its embedded generator), 10x as long so one run lasts > 100 ms.
    s = open(os.path.join(pkg_dir, "bench", "run_bench.sh")).read()
    a = s.index("<< 'PYEOF'\n") + len("<< 'PYEOF'\n")
    b = s.index("\nPYEOF\n", a)
    g = s[a:b]
    assert "2500000 //" in g
    gen = os.path.join(work, "gen.py")
    open(gen, "w").write(g.replace("2500000 //", f"{2500000 * 10} //"))
    subprocess.run(["python3", gen, os.path.join(work, "corpus_gfm.md")], check=True, stdout=subprocess.DEVNULL)


def profile_text(manifest):
    s = open(manifest).read()
    m = re.search(r"\[profile\.release\]\n((?:[^\[\n].*\n?)*)", s)
    return ", ".join(l.strip() for l in m.group(1).splitlines() if l.strip()) if m else None


def measure(spec, args, env):
    pkg_dir = os.path.join(args.pkgs, "packages", spec["id"])
    W = os.path.join(args.work, spec["id"])
    shutil.rmtree(W, ignore_errors=True)
    os.makedirs(W)
    B = os.path.join(W, "bin")
    os.makedirs(B)
    fmt = lambda s: s.replace("{P}", pkg_dir).replace("{W}", W)
    if spec["gen"] == "markdown":
        gen_markdown(pkg_dir, W)
    else:
        for g in spec["gen"]:
            subprocess.run([fmt(x) for x in g], check=True, stdout=subprocess.DEVNULL)
    row = {"id": spec["id"], "package": spec["id"], "against": spec["against"], "programs": sorted(spec["pion"]), "build": {}, "runs": []}

    # ---- Pion: both modes, from an empty cache
    for mode in ("dev", "release"):
        cas = os.path.join(W, "cas-" + mode)
        ts, nbytes = [], None
        for _ in range(3):
            shutil.rmtree(cas, ignore_errors=True)
            t = 0.0
            for name, d in spec["pion"].items():
                dt, _ = must([env["PIONC"], "build", "--" + mode, "-o", os.path.join(B, f"{name}.{mode}"), os.path.join(pkg_dir, d)],
                             args.pkgs, dict(env, PION_CACHE_DIR=cas), f"pionc build --{mode} {d}")
                t += dt
            ts.append(t)
            nbytes = du(cas)
        row["build"]["pion_" + mode] = dict(stats(ts), command=f"pionc build --{mode}" + (" (the default)" if mode == "dev" else ""),
                                            build_bytes=nbytes, binary_bytes=sum(os.path.getsize(os.path.join(B, f"{n}.{mode}")) for n in spec["pion"]))
        shutil.rmtree(cas, ignore_errors=True)

    # ---- Rust: a copy of the crate (cargo may write Cargo.lock), dependencies fetched first
    rdir, rbins = spec["rust"]
    crate = os.path.join(W, "crate")
    shutil.copytree(os.path.join(pkg_dir, rdir), crate)
    had_lock = os.path.exists(os.path.join(crate, "Cargo.lock"))
    if not had_lock:
        must(["cargo", "generate-lockfile"], crate, env, "cargo generate-lockfile")
    must(["cargo", "fetch"], crate, env, "cargo fetch")
    prof = profile_text(os.path.join(crate, "Cargo.toml"))
    for mode, flags, extra, what in RUST_MODES:
        if mode == "release_lto" and prof is None:
            continue
        target = os.path.join(W, "target-" + mode)
        ts, nbytes, compiled = [], None, None
        for _ in range(2):
            shutil.rmtree(target, ignore_errors=True)
            dt, out = must(["cargo", "build", "--offline", *flags], crate, dict(env, CARGO_TARGET_DIR=target, **extra), f"cargo build {mode}")
            ts.append(dt)
            nbytes = du(target)
            compiled = len(re.findall(r"^\s*Compiling ", out, re.M))
        sub = "release" if flags else "debug"
        for name, b in rbins.items():
            shutil.copy2(os.path.join(target, sub, b), os.path.join(B, f"{name}.{mode}"))
        row["build"]["rust_" + mode] = dict(stats(ts), command=what, crates_compiled=compiled, build_bytes=nbytes,
                                            binary_bytes=sum(os.path.getsize(os.path.join(B, f"{n}.{mode}")) for n in rbins),
                                            **({"profile": prof} if mode == "release_lto" else {}))
        shutil.rmtree(target, ignore_errors=True)
    row["rust_lockfile"] = "committed" if had_lock else "generated at measurement time"
    # The versions cargo resolved, so a run against a `0.4`-style requirement names what it ran.
    with open(os.path.join(crate, "Cargo.lock")) as f:
        row["rust_resolved"] = dict(re.findall(r'\[\[package\]\]\nname = "([^"]+)"\nversion = "([^"]+)"', f.read()))

    # ---- Go, where the package has a Go counterpart too
    if "go" in spec and shutil.which("go"):
        gdir, gname, gwhat = spec["go"]
        gsrc = os.path.join(W, "go-src")
        shutil.copytree(os.path.join(pkg_dir, gdir), gsrc)
        ge = dict(env, GOFLAGS="-mod=mod", GOMODCACHE=os.path.join(args.work, "gomod"), GOTOOLCHAIN="local")
        subprocess.run(["go", "mod", "download", "all"], cwd=gsrc, env=ge, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        ts, nbytes = [], None
        for _ in range(2):
            gc = os.path.join(W, "gocache")
            subprocess.run(["chmod", "-R", "u+w", gc], stderr=subprocess.DEVNULL)
            shutil.rmtree(gc, ignore_errors=True)
            dt, _ = must(["go", "build", "-o", os.path.join(B, gname + ".go"), "."], gsrc, dict(ge, GOCACHE=gc), "go build")
            ts.append(dt)
            nbytes = du(gc)
        row["build"]["go"] = dict(stats(ts), command=f"go build ({gwhat}), empty GOCACHE", build_bytes=nbytes,
                                  binary_bytes=os.path.getsize(os.path.join(B, gname + ".go")))

    # ---- A differential corpus the bench programs themselves know how to replay
    if "diff" in spec:
        dargs, corpus = spec["diff"]
        outs = {}
        for side, name in (("pion", next(iter(spec["pion"])) + ".release"), ("rust", next(iter(rbins)) + ".release")):
            p = subprocess.run([os.path.join(B, name), *fmt(dargs).split()], stdout=subprocess.PIPE)
            outs[side] = p.stdout
        row["differential"] = {"cases": sum(1 for _ in open(fmt(corpus), "rb")), "identical": outs["pion"] == outs["rust"] and len(outs["pion"]) > 0}

    # ---- Run every artifact on the same input
    cmp = os.path.join(args.pkgs, "scripts", "bench_compare.py")
    for i, (title, pname, rname, a) in enumerate(spec["runs"]):
        impls = [("pion_dev", f"{pname}.dev"), ("pion_release", f"{pname}.release")]
        impls += [("rust_" + m, f"{rname}.{m}") for m, _, _, _ in RUST_MODES if "rust_" + m in row["build"]]
        if "go" in row["build"]:
            impls.append(("go", spec["go"][1] + ".go"))
        jo = os.path.join(W, f"run{i}.json")
        cmd = ["python3", cmp, "--title", title, "--warmup", "1", "--rounds", str(args.rounds), "--baseline", "rust_release", "--json-out", jo]
        for n, b in impls:
            cmd += ["--impl", f"{n}={os.path.join(B, b)} {fmt(a)}".rstrip()]
        dt, rc, out = timed(cmd, W, dict(env, PYTHONDONTWRITEBYTECODE="1"))
        if rc != 0 or not os.path.exists(jo):
            row["runs"].append({"name": title, "failed": out[-800:]})
            continue
        j = json.load(open(jo))
        res = {}
        for it in j.get("results", j.get("implementations", [])):
            res[it["name"]] = {"median_ms": it["median_ms"], "min_ms": it.get("min_ms"), "max_ms": it.get("max_ms"),
                               "samples_ms": it.get("samples_ms"), "peak_rss_bytes": it.get("peak_rss_bytes")}
        row["runs"].append({"name": title, "stdout_sha256": j.get("sha256"), "stdout_identical": True, "results": res})

    # ---- The package's own audit against the upstream library, as far as it runs on this machine
    audit = os.path.join(pkg_dir, "audit", "run_audit.sh")
    if os.path.exists(audit) and not args.no_audit:
        bindir = os.path.join(args.work, "path")
        os.makedirs(bindir, exist_ok=True)
        link = os.path.join(bindir, "pionc")
        if not os.path.exists(link):
            os.symlink(env["PIONC"], link)
        ae = dict(env, PATH=bindir + os.pathsep + env["PATH"], SKIP_PERF="1", AUDIT_OUT=os.path.join(W, "audit"), AUDIT_TMP=os.path.join(W, "audit"),
                  PION_CACHE_DIR=os.path.join(W, "cas-audit"), PYTHONDONTWRITEBYTECODE="1")
        t0 = time.perf_counter()
        try:
            p = subprocess.run(["sh", audit], cwd=args.pkgs, env=ae, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", timeout=900)
            rc, out = p.returncode, p.stdout
        except subprocess.TimeoutExpired as e:
            rc, out = "timeout", (e.stdout or b"").decode("utf-8", "replace") if isinstance(e.stdout, bytes) else (e.stdout or "")
        log = os.path.join(os.path.dirname(args.out), f"audit_{spec['id']}.log")
        open(log, "w").write(out)
        row["audit"] = {"command": f"SKIP_PERF=1 sh packages/{spec['id']}/audit/run_audit.sh", "exit": rc, "seconds": round(time.perf_counter() - t0, 1),
                        "log": os.path.basename(log)}
    row["load_1min_after"] = load()
    dirty = subprocess.run(["git", "status", "--porcelain"], cwd=args.pkgs, stdout=subprocess.PIPE, text=True).stdout.strip()
    row["checkout_clean"] = not dirty
    if dirty:
        subprocess.run(["git", "checkout", "-q", "--", "."], cwd=args.pkgs)
        subprocess.run(["git", "clean", "-qfd"], cwd=args.pkgs)
        row["checkout_dirt"] = dirty[:400]
    shutil.rmtree(W, ignore_errors=True)
    return row


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pkgs", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--only", type=lambda s: s.split(","), default=None)
    ap.add_argument("--rounds", type=int, default=7)
    ap.add_argument("--no-audit", action="store_true")
    args = ap.parse_args()
    args.pkgs, args.work, args.out = os.path.abspath(args.pkgs), os.path.abspath(args.work), os.path.abspath(args.out)
    os.makedirs(args.work, exist_ok=True)
    env = dict(os.environ)
    if "PIONC" not in env:
        raise SystemExit("set PIONC")
    env.pop("CARGO_TARGET_DIR", None)
    sh = lambda c: subprocess.run(c, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True).stdout.strip()
    cpu = next((l.split(":", 1)[1].strip() for l in open("/proc/cpuinfo") if l.startswith("model name")), "")
    out = {"suite": "ci_loop_x", "date": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
           "host": {"cpu": cpu, "cores": os.cpu_count(), "os": " ".join(os.uname()[i] for i in (0, 2, 4)), "load_1min_start": load()},
           "toolchains": {"pionc": sh([env["PIONC"], "--version"]), "rustc": sh(["rustc", "--version"]), "cargo": sh(["cargo", "--version"]),
                          **({"go": sh(["go", "version"])} if shutil.which("go") else {})},
           "pion_packages_commit": sh(["git", "-C", args.pkgs, "rev-parse", "HEAD"]), "pion_commit": os.environ.get("PION_REV", "unknown"),
           "method": {"build": "every program of the package's bench/ directory built from clean: empty Pion cache, empty cargo target directory, "
                               "empty GOCACHE; dependencies downloaded beforehand; median of the rounds",
                      "run": f"scripts/bench_compare.py of the pion-packages checkout: 1 warmup + {args.rounds} rounds, the programs taking turns, "
                             "identical stdout required of all of them"},
           "pairs": [], "failed": {}}
    for spec in SPECS:
        if args.only and spec["id"] not in args.only:
            continue
        t0 = time.time()
        try:
            row = measure(spec, args, env)
        except Exception as e:  # one library failing must not lose the others
            out["failed"][spec["id"]] = str(e)[-1500:]
            sys.stderr.write(f"[x] {spec['id']}: FAILED {str(e)[-600:]}\n")
            subprocess.run(["git", "checkout", "-q", "--", "."], cwd=args.pkgs)
            continue
        out["pairs"].append(row)
        with open(args.out, "w") as f:
            json.dump(out, f, indent=2)
            f.write("\n")
        sys.stderr.write(f"[x-row] {json.dumps(row)}\n[x] {spec['id']}: {int(time.time() - t0)}s load {row['load_1min_after']}\n")
    out["host"]["load_1min_end"] = load()
    with open(args.out, "w") as f:
        json.dump(out, f, indent=2)
        f.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
