#!/usr/bin/env python3
"""Size of each library of group A on both sides: lines of library source without tests.

Pion: packages/<name>/src/*.pion without *_test.pion (the packages have no dependencies).
Rust: the crate's src/ without its `#[cfg(test)]` modules, and separately every crate it needs at
run time (the normal-dependency closure cargo resolves for the package's bench crate).
"code" lines are non-blank lines that are not only a comment.

  python3 benchmarks/ci_loop/scale.py --pkgs <pion-packages checkout> --work <dir> --out scale.json
"""
import argparse, json, os, re, shutil, subprocess, sys

PAIRS = [("semver", "bench/rust_semver", "semver"), ("url", "bench/rust", "url"), ("toml", "bench/rust_bench", "toml"),
         ("csv", "bench/rust", "csv"), ("glob", "bench/rust_globset", "globset"), ("markdown", "bench/rust_bench", "pulldown-cmark"),
         ("unicode_segment", "bench/rust_bench", "unicode-segmentation")]


def count(text, rust):
    if rust:
        # Drop a trailing `#[cfg(test)] mod …` (the convention for unit tests) and block comments.
        m = re.search(r"^#\[cfg\(test\)\]\s*\n\s*(pub\s+)?mod\s+\w+\s*\{", text, re.M)
        if m:
            text = text[:m.start()]
        text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    total = code = 0
    for line in text.splitlines():
        total += 1
        s = line.strip()
        if s and not s.startswith("//"):
            code += 1
    return total, code


def tree(root, ext, rust, skip=lambda p: False):
    t = c = n = 0
    for d, dirs, files in os.walk(root):
        dirs[:] = [x for x in dirs if x not in ("tests", "benches", "examples", "target")]
        for f in files:
            p = os.path.join(d, f)
            if f.endswith(ext) and not skip(p):
                a, b = count(open(p, encoding="utf-8", errors="replace").read(), rust)
                t, c, n = t + a, c + b, n + 1
    return {"files": n, "lines": t, "code_lines": c}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pkgs", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    out = []
    for name, rdir, crate in PAIRS:
        pk = os.path.join(a.pkgs, "packages", name)
        pion = tree(os.path.join(pk, "src"), ".pion", False, skip=lambda p: p.endswith("_test.pion"))
        tests = {"files": 0, "lines": 0}
        for d, _, files in os.walk(pk):
            if any(x in d for x in ("/bench", "/audit", "/wasm_smoke", "/proofs", "/tools", "/size_probe", "/thread_smoke")):
                continue
            for f in files:
                if f.endswith("_test.pion"):
                    tests["files"] += 1
                    tests["lines"] += sum(1 for _ in open(os.path.join(d, f), errors="replace"))
        w = os.path.join(a.work, name)
        shutil.rmtree(w, ignore_errors=True)
        shutil.copytree(os.path.join(pk, rdir), w)
        md = json.loads(subprocess.run(["cargo", "metadata", "--format-version", "1", "--filter-platform", "x86_64-unknown-linux-gnu"], cwd=w, stdout=subprocess.PIPE, check=True, text=True).stdout)
        pkgs = {p["id"]: p for p in md["packages"]}
        nodes = {n["id"]: n for n in md["resolve"]["nodes"]}
        root = md["resolve"]["root"]
        start = next(d["pkg"] for d in nodes[root]["deps"] if pkgs[d["pkg"]]["name"] == crate)
        seen, todo = [], [start]
        while todo:
            i = todo.pop()
            if i in seen:
                continue
            seen.append(i)
            for d in nodes[i]["deps"]:
                if any(k["kind"] is None for k in d["dep_kinds"]):
                    todo.append(d["pkg"])
        def src(i):
            return tree(os.path.join(os.path.dirname(pkgs[i]["manifest_path"]), "src"), ".rs", True)
        own = src(start)
        deps = sorted(((pkgs[i]["name"] + " " + pkgs[i]["version"], src(i)) for i in seen if i != start), key=lambda x: -x[1]["code_lines"])
        row = {"package": name, "pion": dict(pion, dependencies=0, test_files=tests["files"], test_lines=tests["lines"]),
               "rust": {"crate": crate + " " + pkgs[start]["version"], **own, "runtime_dependencies": len(deps),
                        "dependency_code_lines": sum(d[1]["code_lines"] for d in deps),
                        "dependencies": [{"crate": n, "code_lines": s["code_lines"]} for n, s in deps]}}
        out.append(row)
        print(f"{name}: pion {pion['code_lines']} code lines in {pion['files']} files | {row['rust']['crate']} {own['code_lines']} "
              f"+ {len(deps)} deps {row['rust']['dependency_code_lines']}", file=sys.stderr)
        shutil.rmtree(w, ignore_errors=True)
    json.dump({"suite": "ci_loop_scale", "how": __doc__.strip().split("\n\n")[0] + " " + " ".join(__doc__.strip().split("\n\n")[1].split()), "pairs": out},
              open(a.out, "w"), indent=2)


if __name__ == "__main__":
    main()
