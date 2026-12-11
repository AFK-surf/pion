#!/usr/bin/env python3
"""What one CI run costs: build a library and run its test suite, from a clean checkout.

    python3 loop.py a --pkgs <pion-packages> --work <dir> --out a.json [--only id,...] [--rounds-scale 1]
    python3 benchmarks/ci_loop/loop.py b --pkgs <pion-packages> --work <dir> --out b.json [--only id,...] [--dirs 1,5,10]

Group A, per library pair (a pion-packages package and the Rust or Go library it was ported
from, at the version it was ported from): wall time of `pionc test` against `cargo test`
(default profile; `--release` as a second column) or `go test`, with an empty build cache,
again with nothing changed, and after one private constant is added to the library's source;
plus the bytes of build products each leaves behind and the number of tests each ran.
Dependencies are downloaded beforehand and are not timed.

Group B: the same pairs as one repository, checked out into 1, 5 and 10 working directories,
each built and tested from clean, one directory after another and all at once; total wall
time and total bytes (inside the working directories and in the shared cache apart). Cargo is
measured twice: its default (a `target/` per crate directory) and one shared CARGO_TARGET_DIR.

Environment: PIONC (and whatever it needs: PION_QBE, PION_RT_LIB, PION_RT_SIMD_LIB), cargo,
go. Python 3 standard library only.
"""
import argparse
import json
import os
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import time

# id, pion package, upstream repository, tag, how the test suites relate.
# `same`: "ported" = the package's README says the upstream test files or the same official
# vectors were ported; "different" = each side has its own suite (listed, not a like-for-like).
PAIRS = [
    {"id": "semver", "pion": "semver", "lang": "rust", "repo": "dtolnay/semver", "tag": "1.0.28", "crate": None, "lib": "src/lib.rs",
     "same": "ported", "note": "Pion ports upstream's test_version.rs, test_version_req.rs and test_identifier.rs"},
    {"id": "semver_fair", "pion": "semver", "lang": "rust", "repo": "dtolnay/semver", "tag": "1.0.28", "crate": None, "lib": "src/lib.rs",
     "strip_bench_deps": True, "same": "ported",
     "note": "upstream's own tests with its benchmark-only dev-dependency (criterion) and bench target removed: the same library, "
             "the same tests, nothing else to compile on either side"},
    {"id": "csv", "pion": "csv", "lang": "rust", "repo": "BurntSushi/rust-csv", "tag": "1.4.0", "crate": "csv", "lib": "src/lib.rs", "default_target": True,
     # 41 of its tests start the crate's example programs from a path relative to the test binary; the target
     # directory layout of cargo 1.100 moved the test binary, so they only pass with an earlier cargo.
     "toolchain": "1.98.1",
     "same": "ported", "note": "Pion ports the reader and writer suites, a subset of upstream's tests; cargo 1.98.1 here, because "
                               "41 upstream tests look for the example programs where cargo 1.100 no longer puts them"},
    {"id": "glob", "pion": "glob", "lang": "rust", "repo": "BurntSushi/ripgrep", "tag": "globset-0.4.18", "crate": "globset",
     "lib": "crates/globset/src/lib.rs", "same": "ported", "note": "Pion ports globset's and ignore's vectors"},
    {"id": "toml_go", "pion": "toml", "lang": "go", "repo": "BurntSushi/toml", "tag": "v1.4.0", "crate": None, "lib": "decode.go",
     "same": "ported", "note": "both run the official toml-test cases"},
    {"id": "toml_rs", "pion": "toml", "lang": "rust", "repo": "toml-rs/toml", "tag": "toml-v1.2.2", "crate": "toml", "lib": "crates/toml/src/lib.rs",
     "same": "ported", "note": "both run the official toml-test cases"},
    {"id": "unicode_segment", "pion": "unicode_segment", "lang": "rust", "repo": "unicode-rs/unicode-segmentation", "tag": "v1.12.0", "crate": None,
     "lib": "src/lib.rs", "same": "ported", "note": "both run the Unicode UAX #29 break-test files; the Pion suite also has a test over every code point that takes most of its run time, so compare the build-only rows"},
    {"id": "url", "pion": "url", "lang": "rust", "repo": "servo/rust-url", "tag": "v2.5.9", "crate": "url", "lib": "url/src/lib.rs",
     "same": "ported", "note": "both run WPT urltestdata.json and setters_tests.json; Pion groups the cases into fewer tests"},
    {"id": "markdown", "pion": "markdown", "lang": "rust", "repo": "pulldown-cmark/pulldown-cmark", "tag": "v0.13.1", "crate": "pulldown-cmark",
     "lib": "pulldown-cmark/src/lib.rs", "same": "ported", "note": "both run the CommonMark spec examples and pulldown-cmark's GFM suites"},
    {"id": "json5", "pion": "json5", "lang": "rust", "repo": "callum-oakley/json5-rs", "tag": "1.3.8", "crate": None, "lib": "src/lib.rs",
     "same": "different", "note": "Pion runs the json5-tests and json-patch-tests vectors; the crate has its own tests"},
    {"id": "sql", "pion": "sql", "lang": "rust", "repo": "apache/datafusion-sqlparser-rs", "tag": "v0.53.0", "crate": "sqlparser", "lib": "src/lib.rs",
     "same": "different", "note": "each has its own suite; sqlparser's covers many more dialects"},
    {"id": "html", "pion": "html", "lang": "rust", "repo": "rust-scraper/scraper", "tag": "v0.22.0", "crate": "scraper", "lib": "scraper/src/lib.rs",
     "same": "different", "note": "each has its own suite; scraper builds html5ever, which Pion's package replaces"},
]


def sh(cmd, cwd=None, env=None, check=True, quiet=True):
    p = subprocess.run(cmd, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    if check and p.returncode != 0:
        sys.stderr.write(f"FAILED ({p.returncode}): {' '.join(cmd)}\n{p.stdout[-3000:]}\n")
        raise SystemExit(1)
    return p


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


# ---------------------------------------------------------------- Pion
GROWTH_PACKAGE = "glob"


def pion_src_file(pkg_dir):
    src = os.path.join(pkg_dir, "src")
    lib = os.path.join(src, "lib.pion")
    if os.path.exists(lib):
        return lib
    files = [f for f in os.listdir(src) if f.endswith(".pion") and not f.endswith("_test.pion") and "table" not in f and "data" not in f]
    return os.path.join(src, max(files, key=lambda f: os.path.getsize(os.path.join(src, f))))


def pion_test(pkgs, pkg, cas, env, extra=()):
    e = dict(env, PION_CACHE_DIR=cas)
    dt, rc, out = timed([env["PIONC"], "test", *extra, "--json", os.path.join("packages", pkg)], pkgs, e)
    try:
        d = json.loads(out[out.index("{"):])
        ok, total = d.get("ok") is True and d.get("failed") == 0, d.get("total")
    except (ValueError, KeyError):
        ok, total = False, None
    if rc != 0 or not ok:
        sys.stderr.write(f"pionc test {pkg} failed rc={rc}: {out[-1500:]}\n")
        raise SystemExit(1)
    return dt, total


def pion_edit(pkgs, pkg, n):
    f = pion_src_file(os.path.join(pkgs, "packages", pkg))
    with open(f, "a") as fh:
        fh.write(f"\nlet _ci_bench_edit_{n} : Int = {n}\n")
    return os.path.relpath(f, pkgs)


def pion_restore(pkgs, pkg):
    sh(["git", "checkout", "-q", "--", os.path.join("packages", pkg)], cwd=pkgs)


def measure_pion(pkgs, pkg, work, env, scale):
    cas = os.path.join(work, "cas")
    cold, warm, edit, total = [], [], [], None
    cold_bytes = None
    for _ in range(5 * scale):
        shutil.rmtree(cas, ignore_errors=True)
        dt, total = pion_test(pkgs, pkg, cas, env)
        cold.append(dt)
        cold_bytes = du(cas)
    for _ in range(10 * scale):
        warm.append(pion_test(pkgs, pkg, cas, env)[0])
    build = []
    for _ in range(3 * scale):
        shutil.rmtree(cas + "-b", ignore_errors=True)
        dt, rc, o = timed([env["PIONC"], "test", "--no-run", "--json", os.path.join("packages", pkg)], pkgs, dict(env, PION_CACHE_DIR=cas + "-b"))
        if rc != 0 or '"ok":true' not in o:
            sys.stderr.write(f"pionc test --no-run {pkg} failed rc={rc}: {o[-800:]}\n")
            build = []
            break
        build.append(dt)
    shutil.rmtree(cas + "-b", ignore_errors=True)
    edited = None
    for n in range(1, 5 * scale + 1):
        edited = pion_edit(pkgs, pkg, n)
        edit.append(pion_test(pkgs, pkg, cas, env)[0])
    after_edits = du(cas)
    # How far the cache grows when one file keeps changing (one library is enough), and what the
    # compiler's own eviction leaves when told to keep 1 MB.
    growth = None
    if pkg == GROWTH_PACKAGE:
        for n in range(5 * scale + 1, 51):
            pion_edit(pkgs, pkg, n)
            pion_test(pkgs, pkg, cas, env)
        after_50 = du(cas)
        _, rc, o = timed([env["PIONC"], "cache", "prune", "--json"], pkgs, dict(env, PION_CACHE_DIR=cas, PION_CACHE_MAX_MB="1"))
        growth = {"edits": 50, "cache_bytes": after_50, "after_prune_to_1_mb": du(cas), "prune_ok": rc == 0 and '"ok":true' in o,
                  "policy": "least recently used entries are evicted above $PION_CACHE_MAX_MB (default 2048); `pionc cache prune` runs it on demand"}
    pion_restore(pkgs, pkg)
    dirty = sh(["git", "status", "--porcelain"], cwd=pkgs).stdout.strip()
    shutil.rmtree(cas, ignore_errors=True)
    # The other build mode, for reference: `--release` only strips debug_assert.
    rel = []
    for _ in range(3 * scale):
        shutil.rmtree(cas + "-r", ignore_errors=True)
        rel.append(pion_test(pkgs, pkg, cas + "-r", env, ("--release",))[0])
    shutil.rmtree(cas + "-r", ignore_errors=True)
    deps = []
    in_deps = False
    for line in open(os.path.join(pkgs, "packages", pkg, "pion.toml")):
        if line.startswith("["):
            in_deps = line.strip() == "[dependencies]"
        elif in_deps and "=" in line:
            deps.append(line.split("=", 1)[0].strip())
    return {"command": f"pionc test --json packages/{pkg}", "tests": total, "cold": stats(cold), "warm": stats(warm), "edit": stats(edit),
            "dependencies": deps, "cold_release": stats(rel), "cold_release_command": f"pionc test --release --json packages/{pkg}",
            "cache_growth": growth,
            "cold_includes": "the package, its dependencies in the repository and its test binary, all from source; the runtime library ships prebuilt with the toolchain, as Rust's and Go's standard libraries do",
            "build_only_cold": stats(build) if build else None, "build_only_command": f"pionc test --no-run --json packages/{pkg}",
            "edited_file": edited, "build_bytes_cold": cold_bytes, "build_bytes_after_edits": after_edits, "edits": 5 * scale,
            "bytes_left_in_checkout": 0 if not dirty else None}


# ---------------------------------------------------------------- Rust
RESULT = re.compile(r"test result: \w+\. (\d+) passed; (\d+) failed; (\d+) ignored")


def cargo_cmd(pair, release):
    cmd = ["cargo"] + (["+" + pair["toolchain"]] if pair.get("toolchain") else []) + ["test", "--offline"]
    if pair["crate"]:
        cmd += ["-p", pair["crate"]]
    if release:
        cmd.append("--release")
    return cmd


def cargo_env(pair, env, target):
    """rust-csv's tests look for its example programs under the default target/: leave cargo's default alone there."""
    e = dict(env)
    e.pop("CARGO_TARGET_DIR", None)
    if not pair.get("default_target"):
        e["CARGO_TARGET_DIR"] = target
    return e


def cargo_test(pair, repo, target, env, release):
    e = cargo_env(pair, env, target)
    dt, rc, out = timed(cargo_cmd(pair, release), repo, e)
    m = RESULT.findall(out)
    passed, failed = sum(int(a) for a, _, _ in m), sum(int(b) for _, b, _ in m)
    if rc != 0 or failed or not m:
        sys.stderr.write(f"cargo test {pair['id']} failed rc={rc}: {out[-2500:]}\n")
        raise SystemExit(1)
    cargo_test.last_output = out
    return dt, passed


def target_breakdown(target, release):
    """Bytes of a cargo target directory after a clean test build, by kind of file (apparent sizes)."""
    parts = {"rlib": 0, "rmeta": 0, "executables": 0, "incremental": 0, "other": 0}
    for root, _, files in os.walk(target):
        for f in files:
            path = os.path.join(root, f)
            try:
                size = os.lstat(path).st_size
            except OSError:
                continue
            ext = os.path.splitext(f)[1]
            if os.sep + "incremental" + os.sep in path:
                kind = "incremental"
            elif ext in (".rlib", ".rmeta"):
                kind = ext[1:]
            elif ext == "" and os.access(path, os.X_OK) and not os.path.islink(path):
                kind = "executables"
            else:
                kind = "other"
            parts[kind] += size
    return parts


def rust_prepare(pair, work):
    repo = os.path.join(work, "src-" + pair["id"])
    if not os.path.isdir(repo):
        sh(["git", "clone", "-q", "--depth", "1", "--branch", pair["tag"], f"https://github.com/{pair['repo']}.git", repo])
    if pair.get("strip_bench_deps") and os.path.isdir(os.path.join(repo, "benches")):
        toml_path = os.path.join(repo, "Cargo.toml")
        t = open(toml_path).read()
        t2 = re.sub(r"\[target\.'cfg\(not\(miri\)\)'\.dev-dependencies\]\ncriterion = [^\n]*\n\n", "", t)
        t2 = re.sub(r"\[\[bench\]\]\nname = \"parse\"\nharness = false\n\n", "", t2)
        if "criterion" in t2 or "[[bench]]" in t2:
            raise SystemExit("could not strip the bench dependency")
        open(toml_path, "w").write(t2)
        shutil.rmtree(os.path.join(repo, "benches"))
        sh(["git", "-c", "user.name=x", "-c", "user.email=x@example.com", "commit", "-qam", "drop bench-only dev-dependency"], cwd=repo)
    had_lock = os.path.exists(os.path.join(repo, "Cargo.lock"))
    if not had_lock:
        sh(["cargo", "generate-lockfile"], cwd=repo)
    sh(["cargo", "fetch"], cwd=repo)
    return repo, had_lock


def rust_edit(repo, pair, n):
    with open(os.path.join(repo, pair["lib"]), "a") as fh:
        fh.write(f"\n#[allow(dead_code)]\nconst _CI_BENCH_EDIT_{n}: u32 = {n};\n")


def rust_restore(repo, pair):
    sh(["git", "checkout", "-q", "--", pair["lib"]], cwd=repo)


def measure_rust(pair, work, env, scale, release):
    repo, had_lock = rust_prepare(pair, work)
    target = os.path.join(work, "target-" + pair["id"] + ("-release" if release else ""))
    if pair.get("default_target"):
        target = os.path.join(repo, "target")
    cold, warm, edit, tests = [], [], [], None
    cold_bytes = None
    # The --release column is for reference: one round fewer of each.
    nc, nw, ne = ((2, 3, 2) if release else (3, 5, 3))
    nc, nw, ne = nc * scale, nw * scale, ne * scale
    breakdown = compiled = None
    for _ in range(nc):
        shutil.rmtree(target, ignore_errors=True)
        dt, tests = cargo_test(pair, repo, target, env, release)
        cold.append(dt)
        cold_bytes = du(target)
        breakdown = target_breakdown(target, release)
        compiled = len(re.findall(r"^\s*Compiling ", cargo_test.last_output, re.M))
    for _ in range(nw):
        warm.append(cargo_test(pair, repo, target, env, release)[0])
    build = []
    if not release:
        for _ in range(2 * scale):
            tb = target if pair.get("default_target") else target + "-b"
            shutil.rmtree(tb, ignore_errors=True)
            dt, rc, o = timed(cargo_cmd(pair, release) + ["--no-run"], repo, cargo_env(pair, env, tb))
            if rc != 0:
                sys.stderr.write(f"cargo test --no-run {pair['id']} failed rc={rc}: {o[-800:]}\n")
                build = []
                break
            build.append(dt)
        shutil.rmtree(target + "-b", ignore_errors=True)
        if pair.get("default_target"):
            # The build-only rounds emptied the one target/: bring it back to the warm state the edits start from.
            cargo_test(pair, repo, target, env, release)
    for n in range(1, ne + 1):
        rust_edit(repo, pair, n)
        edit.append(cargo_test(pair, repo, target, env, release)[0])
    after_edits = du(target)
    rust_restore(repo, pair)
    shutil.rmtree(target, ignore_errors=True)
    # Reference: the same clean build without debug info (the default test profile carries it).
    nodebug = None
    if not release:
        e0 = dict(env, CARGO_PROFILE_DEV_DEBUG="0", CARGO_PROFILE_TEST_DEBUG="0")
        nd = []
        for _ in range(2 * scale):
            shutil.rmtree(target, ignore_errors=True)
            nd.append(cargo_test(pair, repo, target, e0, release)[0])
        nodebug = dict(stats(nd), build_bytes_cold=du(target), build_bytes_parts=target_breakdown(target, release),
                       env="CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_TEST_DEBUG=0")
        shutil.rmtree(target, ignore_errors=True)
    return {"command": " ".join(cargo_cmd(pair, release)), "tests": tests, "cold": stats(cold), "warm": stats(warm), "edit": stats(edit),
            "crates_compiled": compiled, "build_bytes_parts": breakdown, "cold_without_debuginfo": nodebug,
            "build_only_cold": stats(build) if build else None,
            "build_only_command": " ".join(cargo_cmd(pair, release) + ["--no-run"]) + " (does not build the doc tests)",
            "edited_file": pair["lib"], "build_bytes_cold": cold_bytes, "build_bytes_after_edits": after_edits, "edits": ne,
            "lockfile": "committed" if had_lock else "generated at measurement time"}


# ---------------------------------------------------------------- Go
def go_env(env, work, pair):
    return dict(env, GOCACHE=os.path.join(work, "gocache-" + pair["id"]), GOMODCACHE=os.path.join(work, "gomod"), GOFLAGS="-mod=mod",
                GOTOOLCHAIN="local")


def go_test(repo, e):
    dt, rc, out = timed(["go", "test", "-json", "./..."], repo, e)
    passed = failed = 0
    for line in out.splitlines():
        if line.startswith("{"):
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            if ev.get("Test"):
                passed += ev.get("Action") == "pass"
                failed += ev.get("Action") == "fail"
    if rc != 0 or failed:
        sys.stderr.write(f"go test failed rc={rc}: {out[-2000:]}\n")
        raise SystemExit(1)
    return dt, passed


def measure_go(pair, work, env, scale):
    repo = os.path.join(work, "src-" + pair["id"])
    if not os.path.isdir(repo):
        sh(["git", "clone", "-q", "--depth", "1", "--branch", pair["tag"], f"https://github.com/{pair['repo']}.git", repo])
    e = go_env(env, work, pair)
    sh(["go", "mod", "download", "all"], cwd=repo, env=e, check=False)
    cold, warm, edit, tests = [], [], [], None
    cold_bytes = None
    for _ in range(3 * scale):
        subprocess.run(["chmod", "-R", "u+w", e["GOCACHE"]], stderr=subprocess.DEVNULL)
        shutil.rmtree(e["GOCACHE"], ignore_errors=True)
        dt, tests = go_test(repo, e)
        cold.append(dt)
        cold_bytes = du(e["GOCACHE"])
    for _ in range(5 * scale):
        warm.append(go_test(repo, e)[0])
    build = []
    eb = dict(e, GOCACHE=e["GOCACHE"] + "-b")
    for _ in range(2 * scale):
        shutil.rmtree(eb["GOCACHE"], ignore_errors=True)
        dt, rc, o = timed(["go", "test", "-run", "^$", "./..."], repo, eb)
        if rc != 0:
            build = []
            break
        build.append(dt)
    shutil.rmtree(eb["GOCACHE"], ignore_errors=True)
    for n in range(1, 3 * scale + 1):
        with open(os.path.join(repo, pair["lib"]), "a") as fh:
            fh.write(f"\nvar _ciBenchEdit{n} = {n}\n")
        edit.append(go_test(repo, e)[0])
    after_edits = du(e["GOCACHE"])
    sh(["git", "checkout", "-q", "--", pair["lib"]], cwd=repo)
    shutil.rmtree(e["GOCACHE"], ignore_errors=True)
    return {"command": "go test ./...", "tests": tests, "cold": stats(cold), "warm": stats(warm), "edit": stats(edit),
            "build_only_cold": stats(build) if build else None, "build_only_command": "go test -run '^$' ./...",
            "edited_file": pair["lib"], "build_bytes_cold": cold_bytes, "build_bytes_after_edits": after_edits, "edits": 3 * scale,
            "note": "cold = empty GOCACHE (the standard library packages it needs are compiled too); a warm `go test` reports cached test results without running them"}


# ---------------------------------------------------------------- group A
def versions(env):
    v = {"pionc": sh([env["PIONC"], "--version"]).stdout.strip(), "rustc": sh(["rustc", "--version"]).stdout.strip(),
         "cargo": sh(["cargo", "--version"]).stdout.strip()}
    if shutil.which("go"):
        v["go"] = sh(["go", "version"]).stdout.strip()
    return v


def host():
    cpu = ""
    for line in open("/proc/cpuinfo"):
        if line.startswith("model name"):
            cpu = line.split(":", 1)[1].strip()
            break
    return {"cpu": cpu, "cores": os.cpu_count(), "os": " ".join(os.uname()[i] for i in (0, 2, 4))}


def group_a(args, env):
    pairs = [p for p in PAIRS if not args.only or p["id"] in args.only]
    out = {"suite": "ci_loop_a", "date": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "host": dict(host(), load_1min_start=load()),
           "toolchains": versions(env), "pion_packages_commit": sh(["git", "rev-parse", "HEAD"], cwd=args.pkgs).stdout.strip(),
           "pion_commit": os.environ.get("PION_REV", "unknown"),
           "method": {"statistic": "wall seconds of the whole command, median of the rounds; cold = empty build cache, warm = run again with nothing changed, edit = one private constant added to the library",
                      "rounds": "Pion 5 cold / 10 warm / 5 edit; cargo test and go test 3 / 5 / 3; cargo test --release 2 / 3 / 2", "dependencies": "sources downloaded beforehand, not timed: every side starts with all source on disk and no build products; what gets compiled includes the dependencies",
                      "build_only": "the same from an empty cache without running the tests (build_only_cold); the difference to cold is running them"},
           "pairs": []}
    pion_done = {}
    for p in pairs:
        t0 = time.time()
        if p["pion"] not in pion_done:
            pion_done[p["pion"]] = measure_pion(args.pkgs, p["pion"], args.work, env, args.rounds_scale)
        row = {"id": p["id"], "package": p["pion"], "against": f"{p['repo']} {p['tag']}", "language": p["lang"], "test_suites": p["same"],
               "note": p["note"], "pion": pion_done[p["pion"]]}
        try:
            if p["lang"] == "rust":
                row["other"] = measure_rust(p, args.work, env, args.rounds_scale, False)
                row["other_release"] = measure_rust(p, args.work, env, args.rounds_scale, True)
            else:
                row["other"] = measure_go(p, args.work, env, args.rounds_scale)
        except SystemExit:
            # The reason is on stderr; the pair is left out rather than half-measured.
            out.setdefault("failed", []).append(p["id"])
            sys.stderr.write(f"[a] {p['id']}: FAILED, left out\n")
            continue
        out["pairs"].append(row)
        row["load_1min_after"] = load()
        sys.stderr.write("[a-row] " + json.dumps(row) + "\n")
        sys.stderr.write(f"[a] {p['id']}: pion cold {row['pion']['cold']['median_s']}s {row['pion']['build_bytes_cold']} B {row['pion']['tests']} tests | "
                         f"other cold {row['other']['cold']['median_s']}s {row['other']['build_bytes_cold']} B {row['other']['tests']} tests | "
                         f"{time.time() - t0:.0f}s load {load()}\n")
        with open(args.out, "w") as f:
            json.dump(out, f, indent=2)
            f.write("\n")
    out["host"]["load_1min_end"] = load()
    with open(args.out, "w") as f:
        json.dump(out, f, indent=2)
        f.write("\n")


# ---------------------------------------------------------------- group B
def run_all(cmds, concurrent):
    """cmds: one list of (argv, cwd, env) per working directory.
    Returns (wall seconds, failures): a working directory whose command fails is recorded, with
    the tail of its output, and the others go on, so one flaky test does not lose the cell."""
    t0 = time.perf_counter()
    failures = []
    if concurrent:
        procs = []
        for seq in cmds:
            script = " && ".join("(cd %s && %s)" % (shlex.quote(cwd), " ".join(shlex.quote(a) for a in argv)) for argv, cwd, _ in seq)
            procs.append(subprocess.Popen(["sh", "-c", script], env=seq[0][2], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace"))
        for i, pr in enumerate(procs):
            out, _ = pr.communicate()
            if pr.returncode != 0:
                failures.append({"dir": i, "rc": pr.returncode, "output_tail": out[-4000:]})
    else:
        for i, seq in enumerate(cmds):
            for argv, cwd, e in seq:
                p = subprocess.run(argv, cwd=cwd, env=e, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
                if p.returncode != 0:
                    failures.append({"dir": i, "rc": p.returncode, "command": " ".join(argv), "output_tail": p.stdout[-4000:]})
    for f in failures:
        sys.stderr.write(f"run failed: {json.dumps(f)[:4000]}\n")
    return time.perf_counter() - t0, failures


def group_b(args, env):
    norun = ["--no-run"] if args.no_run else []
    # semver_fair is group A's same-tests variant of semver: one semver per side here.
    pairs = [p for p in PAIRS if p["lang"] == "rust" and p["id"] != "semver_fair" and (not args.only or p["id"] in args.only)]
    pkgs_list = sorted({p["pion"] for p in pairs})
    base = os.path.join(args.work, "b")
    shutil.rmtree(base, ignore_errors=True)
    os.makedirs(base)
    # One "repository" per side: the Pion packages (and what they depend on) in one checkout,
    # the upstream crates side by side in one directory.
    for p in pairs:
        rust_prepare(p, args.work)
    # One untimed clean run of every library on each side first: a library whose tests do not
    # pass here is left out of every cell (and named in the result) instead of failing one later.
    probe, dropped = {}, []
    for p in list(pairs):
        tmp = os.path.join(base, "probe-target")
        try:
            dt, n = cargo_test(p, os.path.join(args.work, "src-" + p["id"]), tmp, env, False)
            probe[p["id"]] = {"cargo_test_cold_s": round(dt, 2), "cargo_tests": n, "target_bytes": du(tmp)}
        except SystemExit:
            dropped.append(p["id"])
            pairs.remove(p)
        shutil.rmtree(tmp, ignore_errors=True)
        # A pair that keeps cargo's default target/ (csv) built into its source directory:
        # measure it, then remove it, or every working directory below would start warm.
        own = os.path.join(args.work, "src-" + p["id"], "target")
        if p["id"] in probe and p.get("default_target"):
            probe[p["id"]]["target_bytes"] = du(own)
        shutil.rmtree(own, ignore_errors=True)
        sys.stderr.write(f"[b] probe {p['id']}: {probe.get(p['id'], 'DROPPED')}\n")
    pkgs_list = sorted({p["pion"] for p in pairs})
    for k in pkgs_list:
        pion_test(args.pkgs, k, os.path.join(base, "probe-cas"), env)
    shutil.rmtree(os.path.join(base, "probe-cas"), ignore_errors=True)
    out = {"suite": "ci_loop_b", "date": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "host": dict(host(), load_1min_start=load()),
           "toolchains": versions(env), "pion_packages_commit": sh(["git", "rev-parse", "HEAD"], cwd=args.pkgs).stdout.strip(),
           "pion_commit": os.environ.get("PION_REV", "unknown"), "libraries": [p["id"] for p in pairs], "left_out": dropped, "probe": probe,
           "method": {"work": ("every working directory builds the test binaries of all the libraries from clean and does not run them (`--no-run`)" if norun else
                               "every working directory builds and tests all the libraries from clean, once"), "statistic": "one run per cell, wall seconds",
                      "dependencies": "downloaded beforehand, not timed"}, "rows": []}
    for n in args.dirs:
        for concurrent in (False, True):
            # ---- Pion: n checkouts, one CAS
            root = os.path.join(base, "pion")
            shutil.rmtree(root, ignore_errors=True)
            os.makedirs(root)
            cas = os.path.join(root, "cas")
            cmds = []
            for i in range(n):
                d = os.path.join(root, f"w{i}")
                sh(["git", "worktree", "add", "-q", "--detach", d, "HEAD"], cwd=args.pkgs)
                e = dict(env, PION_CACHE_DIR=cas)
                cmds.append([([env["PIONC"], "test", *norun, "--json", os.path.join("packages", k)], d, e) for k in pkgs_list])
            before = sum(du(os.path.join(root, f"w{i}")) for i in range(n))
            wall, failed = run_all(cmds, concurrent)
            after = sum(du(os.path.join(root, f"w{i}")) for i in range(n))
            out["rows"].append({"who": "pion", "config": "one shared CAS (the default)", "dirs": n, "concurrent": concurrent, "wall_s": round(wall, 3),
                                "bytes_in_working_dirs": after - before, "bytes_shared_cache": du(cas), "load_1min": load(), "failed": failed})
            for i in range(n):
                sh(["git", "worktree", "remove", "--force", os.path.join(root, f"w{i}")], cwd=args.pkgs)
            shutil.rmtree(root, ignore_errors=True)
            sys.stderr.write(f"[b] {json.dumps(out['rows'][-1])}\n")
            # ---- Cargo: default (target/ inside each crate directory) and one shared CARGO_TARGET_DIR
            for shared in (False, True):
                root = os.path.join(base, "rust")
                shutil.rmtree(root, ignore_errors=True)
                os.makedirs(root)
                cmds = []
                for i in range(n):
                    d = os.path.join(root, f"w{i}")
                    os.makedirs(d)
                    seq = []
                    for p in pairs:
                        dst = os.path.join(d, p["id"])
                        src = os.path.join(args.work, "src-" + p["id"])
                        shutil.copytree(src, dst, symlinks=True, ignore=lambda d, names, src=src: ["target"] if d == src else [])
                        e = dict(env)
                        e.pop("CARGO_TARGET_DIR", None)
                        if shared:
                            e["CARGO_TARGET_DIR"] = os.path.join(root, "shared-target")
                        seq.append((cargo_cmd(p, False) + norun, dst, e))
                    cmds.append(seq)
                before = sum(du(os.path.join(root, f"w{i}")) for i in range(n))
                wall, failed = run_all(cmds, concurrent)
                after = sum(du(os.path.join(root, f"w{i}")) for i in range(n))
                out["rows"].append({"who": "cargo", "failed": failed, "config": "one shared CARGO_TARGET_DIR" if shared else "default: target/ in each crate directory",
                                    "dirs": n, "concurrent": concurrent, "wall_s": round(wall, 3), "bytes_in_working_dirs": after - before,
                                    "bytes_shared_cache": du(os.path.join(root, "shared-target")) if shared else 0, "load_1min": load()})
                shutil.rmtree(root, ignore_errors=True)
                sys.stderr.write(f"[b] {json.dumps(out['rows'][-1])}\n")
                with open(args.out, "w") as f:
                    json.dump(out, f, indent=2)
                    f.write("\n")
    out["host"]["load_1min_end"] = load()
    with open(args.out, "w") as f:
        json.dump(out, f, indent=2)
        f.write("\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("group", choices=["a", "b"])
    ap.add_argument("--pkgs", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--only", type=lambda s: s.split(","), default=None)
    ap.add_argument("--rounds-scale", type=int, default=1)
    ap.add_argument("--dirs", type=lambda s: [int(x) for x in s.split(",")], default=[1, 5, 10])
    ap.add_argument("--no-run", action="store_true", help="group b: build the test binaries only")
    args = ap.parse_args()
    args.pkgs, args.work, args.out = os.path.abspath(args.pkgs), os.path.abspath(args.work), os.path.abspath(args.out)
    os.makedirs(args.work, exist_ok=True)
    env = dict(os.environ)
    if "PIONC" not in env:
        raise SystemExit("set PIONC")
    env.pop("CARGO_TARGET_DIR", None)
    (group_a if args.group == "a" else group_b)(args, env)
    return 0


if __name__ == "__main__":
    sys.exit(main())
