#!/usr/bin/env python3
"""Assembles out/packages-results.json from the per-comparison reports of scripts/bench-packages.sh.

    python3 benchmarks/packages/assemble.py <out.json> <res dir> [<res dir> ...]

Each <res dir> holds env.txt and one bench_compare.py report per comparison. This file is also
the record of what every comparison is: the workload, who Pion is compared with, how the two
outputs are checked, and what the two sides do differently (`parity`). A comparison whose two
sides do not do the same work says so here and carries `"equal_work": false`; one whose
counterpart is not a native implementation carries `"native_counterpart": false`.
Python 3 standard library only.
"""
import json
import os
import subprocess
import sys

# id (the report's file name), package, workload, baseline implementation, what it is,
# the output check, equal_work, parity note.
COMPARISONS = [
    {
        "id": "json5_parse",
        "package": "json5",
        "workload": "parse a 95.6 KB commented JSON5 config into a value tree, 300 times, and walk it",
        "against": "Rust json5 1.3.8 into serde_json::Value (preserve_order), LTO",
        "check": "identical stdout: node counts and hashes of every key and string of the tree",
        "equal_work": True,
        "parity": "Both build an owned tree with numbers parsed to doubles. Objects are an insertion-ordered array of pairs in Pion and an IndexMap (ordered hash map) in serde_json.",
    },
    {
        "id": "json5_roundtrip",
        "package": "json5",
        "workload": "parse the same config and serialize it to standard JSON, 200 times",
        "against": "Rust json5 1.3.8 + serde_json 1.0.140",
        "check": "identical stdout: total bytes and a hash of the JSON text",
        "equal_work": True,
        "parity": "As json5_parse, plus one serialization.",
    },
    {
        "id": "json5_patch",
        "package": "json5",
        "workload": "50,000 JSON Pointer lookups + 50,000 seven-operation JSON Patch applications",
        "against": "Rust serde_json pointer + json-patch 4.2.0",
        "check": "identical stdout: hit counts and hashes of the looked-up and patched values",
        "equal_work": True,
        "parity": "Both clone the document before each patch.",
    },
    {
        "id": "sql_parse",
        "package": "sql",
        "workload": "parse 10 production-style PostgreSQL statements into an AST, 2,000 times",
        "against": "Rust sqlparser 0.53.0 (PostgreSqlDialect), LTO, system allocator",
        "check": "identical stdout: statement count and a hash of the statement kinds",
        "equal_work": True,
        "parity": "Both build a full AST per statement and free it. sqlparser's AST covers many more dialects and records a source location per token; the check compares statement kinds, not the trees. sqlparser allocates heavily: with mimalloc linked in (rust_sqlparser_mimalloc) it is 1.4x faster than with glibc malloc.",
    },
    {
        "id": "sql_tokenize",
        "package": "sql",
        "workload": "tokenize a 970 KB SQL script, 10 times",
        "against": "Rust sqlparser 0.53.0 tokenizer",
        "check": "identical stdout: non-whitespace token count",
        "equal_work": True,
        "parity": "Both materialize the token array. sqlparser's tokens own their strings and carry locations.",
    },
    {
        "id": "sql_roundtrip",
        "package": "sql",
        "workload": "parse, print back to SQL, parse again and compare the two ASTs, 10 statements x 1,000",
        "against": "Rust sqlparser 0.53.0",
        "check": "identical stdout: counts and kind hash; each side also checks its own two ASTs are equal",
        "equal_work": True,
        "parity": "As sql_parse; the printed SQL of the two sides is not compared with each other.",
    },
    {
        "id": "fts_10000_20",
        "package": "fts",
        "workload": "index 10,000 short multilingual documents (620 KB) in memory, then 600 ranked queries (top 20 by BM25)",
        "against": "SQLite 3.45.1 FTS5 (C, the system library), :memory:, ORDER BY bm25()",
        "check": "identical stdout: the ids of the top 20 hits of every query, in order",
        "equal_work": True,
        "parity": "Same documents, same queries, same ranked results. SQLite FTS5 is the index of a database engine: its format can be stored on disk, updated incrementally and rolled back, and each ranked hit reads the document length from a table. Pion's fts is an in-memory index only. Documents average 62 bytes over a small vocabulary, so most query terms match hundreds of documents. FTS5's `ORDER BY rank` form (sqlite_fts5_rank) was also timed and is slower here.",
    },
    {
        "id": "fts_10000_1",
        "package": "fts",
        "workload": "the same index build, then 30 queries (index-dominated; runs 30-70 ms, too short to rank on its own)",
        "against": "SQLite 3.45.1 FTS5",
        "check": "identical stdout",
        "equal_work": True,
        "parity": "As fts_10000_20. Pion tokenizes the raw text; SQLite re-tokenizes the token text Pion produced with its unicode61 tokenizer.",
    },
    {
        "id": "fts_10000_100",
        "package": "fts",
        "workload": "the same index build, then 3,000 queries",
        "against": "SQLite 3.45.1 FTS5",
        "check": "identical stdout",
        "equal_work": True,
        "parity": "As fts_10000_20.",
    },
    {
        "id": "fts_100000_1",
        "package": "fts",
        "workload": "index 100,000 documents (6.2 MB), then 30 queries",
        "against": "SQLite 3.45.1 FTS5",
        "check": "identical stdout",
        "equal_work": True,
        "parity": "As fts_10000_20. Pion's peak RSS is higher here (54 MB against 35 MB).",
    },
    {
        "id": "fts_100000_20",
        "package": "fts",
        "workload": "index 100,000 documents, then 600 queries",
        "against": "SQLite 3.45.1 FTS5",
        "check": "identical stdout",
        "equal_work": True,
        "parity": "As fts_10000_20.",
    },
    {
        "id": "markdown_html",
        "package": "markdown",
        "workload": "render a 25 MB GitHub-flavored Markdown document to HTML",
        "against": "Rust pulldown-cmark 0.13, thin LTO",
        "check": "identical stdout: the 49.7 MB of HTML",
        "equal_work": True,
        "parity": "None found. The document is one 1.2 KB section repeated.",
    },
    {
        "id": "markdown_ast",
        "package": "markdown",
        "workload": "parse the same document into a tree (parse_document)",
        "against": None,
        "check": "none: pulldown-cmark has no tree",
        "equal_work": None,
        "parity": "No counterpart; Pion's own figure.",
    },
    {
        "id": "wgsl",
        "package": "wgsl",
        "workload": "compile 3 WGSL shaders (5 KB: PBR vertex + fragment, compute reduction, particles) to MSL and GLSL, 2,800 compiles",
        "against": "Rust naga 24.0.0: parse to IR, Validator with all flags, MSL and GLSL writers",
        "check": "identical stdout: 6 counters (entry points, bindings, successful outputs); the generated code is not compared",
        "equal_work": False,
        "parity": "Not the same pipeline: naga lowers to an IR and runs its full validator (uniformity analysis included); Pion validates on the syntax tree and emits directly. Both outputs compile with the real Metal and GLSL compilers (checked by the package audit, not here). The corpus is three small shaders.",
    },
    {
        "id": "texmath_mathcore",
        "package": "texmath",
        "workload": "render 61 formulas both libraries support to MathML, 1,000 times",
        "against": "Rust math-core 0.9.0",
        "check": "identical MathML after normalization (attribute order, whitespace)",
        "equal_work": True,
        "parity": "54 of the 61 formulas are variants of one fraction / square-root template.",
    },
    {
        "id": "texmath_katex",
        "package": "texmath",
        "workload": "render 500 formulas to MathML, 100 times",
        "against": "KaTeX 0.19.1 on Node.js 24 (JavaScript, not a native implementation)",
        "check": "identical stdout: the MathML of all 500 formulas, byte for byte",
        "equal_work": True,
        "native_counterpart": False,
        "parity": "KaTeX is JavaScript on V8 and its time includes starting Node and warming its JIT. Shown for the byte-identical output, not as a native comparison.",
    },
    {
        "id": "useg_multilingual",
        "package": "unicode_segment",
        "workload": "grapheme, word, Unicode-word and sentence boundaries of a 34 KB multilingual text, 400 passes of each",
        "against": "Rust unicode-segmentation 1.12.0, LTO",
        "check": "identical stdout: counts and a hash of every boundary offset",
        "equal_work": True,
        "parity": "None found. unicode-segmentation is the common Rust crate; ICU4X was not measured.",
    },
    {
        "id": "useg_technical",
        "package": "unicode_segment",
        "workload": "the same four passes over a 31 KB technical text (dense punctuation and numbers), 400 times",
        "against": "Rust unicode-segmentation 1.12.0",
        "check": "identical stdout",
        "equal_work": True,
        "parity": "As useg_multilingual.",
    },
    {
        "id": "html_parse",
        "package": "html",
        "workload": "parse an HTML5 document into a tree and walk it (elements, links, text), 20 times",
        "against": "Rust scraper 0.22 (html5ever); Go golang.org/x/net/html also timed",
        "check": "identical stdout: element, link and text-byte counts of the tree",
        "equal_work": True,
        "parity": "All three build a full tree with the HTML5 tree-construction rules.",
    },
    {
        "id": "html_select",
        "package": "html",
        "workload": "parse one document, then run 5 CSS selectors 50 times each",
        "against": "Rust scraper 0.22 (selectors, as in Servo)",
        "check": "identical stdout: match count and tag bytes",
        "equal_work": True,
        "parity": "Selectors are compiled once on both sides; the one parse is inside the timed run.",
    },
    {
        "id": "html_sanitize",
        "package": "html",
        "workload": "sanitize user-generated HTML with scripts and event handlers, 20 times",
        "against": "Rust ammonia 4.0.0",
        "check": "identical stdout: total bytes and a hash of the cleaned HTML",
        "equal_work": True,
        "parity": "The cleaned HTML is byte-identical, so the allow-lists agree on this input.",
    },
    {
        "id": "gif_static",
        "package": "gif",
        "workload": "decode a 512x512 GIF to RGBA, 180 times",
        "against": "Go image/gif (standard library)",
        "check": "identical stdout: the RGBA pixels",
        "equal_work": True,
        "parity": "Go's decoder returns palette indices; the palette-to-RGBA loop on the Go side is written in the benchmark. No C decoder was measured.",
    },
    {
        "id": "gif_anim",
        "package": "gif",
        "workload": "decode and composite a 24-frame 256x256 animation (4 disposal modes, transparency), 90 times",
        "against": "Go image/gif",
        "check": "identical stdout: the RGBA pixels of every composited frame",
        "equal_work": True,
        "parity": "Pion's package composites frames itself; Go's does not, so the compositing loop on the Go side is written in the benchmark.",
    },
    {
        "id": "webp_vp8l_512x512",
        "package": "webp",
        "workload": "decode a lossless 512x512 WebP to RGBA, 30 times",
        "against": "Go golang.org/x/image/webp; libwebp (C) also timed where its pixels are identical",
        "check": "identical stdout: the RGBA pixels",
        "equal_work": True,
        "parity": "libwebp is the implementation browsers ship; the Go decoder is the baseline the package was written against.",
    },
    {
        "id": "webp_vp8_512x512",
        "package": "webp",
        "workload": "decode a lossy 512x512 WebP to RGBA, 30 times",
        "against": "Go golang.org/x/image/webp",
        "check": "identical stdout: the RGBA pixels",
        "equal_work": True,
        "parity": "libwebp's pixels differ here (its own chroma upsampling), so it is timed alone as a reference (webp_vp8_512x512_libwebp).",
    },
    {
        "id": "webp_vp8x_alph_512x512",
        "package": "webp",
        "workload": "decode a lossy 512x512 WebP with an alpha plane to RGBA, 30 times",
        "against": "Go golang.org/x/image/webp",
        "check": "identical stdout: the RGBA pixels",
        "equal_work": True,
        "parity": "As webp_vp8_512x512.",
    },
    {
        "id": "webp_encode_z4",
        "package": "webp",
        "workload": "encode a 512x512 RGBA image to lossless WebP, 10 times",
        "against": "libwebp (C), lossless method 4 (its default effort)",
        "check": "none on stdout: the two files differ in size; both decode back to the input (package bench)",
        "equal_work": False,
        "parity": "Not the same work: an encoder trades time for size, and the two files are not the same size (see `encode_sizes`). Methods 0 and 6 are in webp_encode_z0 / webp_encode_z6.",
    },
]
for extra, base in (("webp_encode_z0", "webp_encode_z4"), ("webp_encode_z6", "webp_encode_z4")):
    c = dict(next(c for c in COMPARISONS if c["id"] == base))
    c["id"] = extra
    c["against"] = "libwebp (C), lossless method " + extra[-1]
    COMPARISONS.append(c)
for corpus, what in (
    ("design_system", "a 2.1 MB design-system stylesheet"),
    ("color_heavy", "a 1.8 MB stylesheet of color declarations"),
    ("selector_heavy", "a 1.3 MB stylesheet of long selector lists"),
    ("nesting_heavy", "a 1.7 MB stylesheet nested 4 levels deep"),
    ("custom_props", "a 2.0 MB stylesheet of custom properties"),
):
    COMPARISONS.append(
        {
            "id": "css_tree_" + corpus,
            "package": "css",
            "workload": f"parse {what} into a rule tree, 10 times",
            "against": "an owned rule tree of the same shape built on Rust cssparser 0.35.0 (the tokenizer and rule parser of Servo / Firefox), LTO",
            "check": "not checked in this run (the two programs print different totals); the package audit compares the trees",
            "equal_work": True,
            "counterpart_written_for_benchmark": True,
            "parity": "cssparser has no tree of its own: the Rust tree is written in the package's audit to mirror Pion's Stylesheet.",
        }
    )
    COMPARISONS.append(
        {
            "id": "css_tokenize_" + corpus,
            "package": "css",
            "workload": f"count the tokens of {what}, 10 times",
            "against": "a token walk over Rust cssparser 0.35.0",
            "check": "identical stdout: non-whitespace token count",
            "equal_work": False,
            "parity": "Not the same work: Pion's count-only entry point does not build tokens; cssparser's walk decodes each token (numbers, escapes). Pion's token-building tokenize() is about half cssparser's speed (package report).",
        }
    )


def read_env(path):
    env = {}
    with open(path) as f:
        for line in f:
            k, _, v = line.rstrip("\n").partition(": ")
            env[k] = v
    return env


def run_loads(d):
    """1-min load at the first and last `## <section> | load a b c` line of a run's log."""
    loads = []
    log = os.path.join(d, "run.log")
    if os.path.exists(log):
        for line in open(log):
            if line.startswith("## ") and "| load " in line:
                loads.append(float(line.split("| load ")[1].split()[0]))
    return (loads[0], loads[-1]) if loads else (None, None)


def entry(r):
    return {
        "name": r["name"],
        "median_ms": r["median_ms"],
        "min_ms": r["min_ms"],
        "max_ms": r["max_ms"],
        "peak_rss_bytes": r["peak_rss_bytes"],
    }


def main():
    if len(sys.argv) < 3:
        sys.stderr.write(__doc__)
        return 2
    out_path, dirs = sys.argv[1], sys.argv[2:]
    envs = [read_env(os.path.join(d, "env.txt")) for d in dirs]
    env = envs[0]
    for other in envs[1:]:
        for k in ("pion_commit", "pion_packages_commit", "cpu", "cores"):
            if other.get(k) != env.get(k):
                raise SystemExit(f"runs disagree on {k}: {env.get(k)!r} vs {other.get(k)!r}")
    comparisons, skipped = [], []
    rounds = None
    for c in COMPARISONS:
        path = next((p for p in (os.path.join(d, c["id"] + ".json") for d in dirs) if os.path.exists(p)), None)
        if path is None:
            skipped.append(c["id"])
            continue
        with open(path) as f:
            rep = json.load(f)
        rounds = rep["rounds"]
        res = {r["name"]: r for r in rep["results"]}
        pion = res["pion"]
        item = {
            "id": c["id"],
            "package": c["package"],
            "workload": c["workload"],
            "against": c["against"],
            "native_counterpart": c.get("native_counterpart", c["against"] is not None),
            "equal_work": c["equal_work"],
            # True when the other side's program is more than a call into its library: a tree,
            # a minifier or similar written for this comparison on top of the library.
            "counterpart_written_for_benchmark": c.get("counterpart_written_for_benchmark", False),
            "output_check": c["check"],
            "parity": c["parity"],
            "baseline": rep["baseline"] if c["against"] else None,
            # Baseline median over Pion's median: above 1 Pion is the faster one.
            "pion_speedup": round(res[rep["baseline"]]["median_ms"] / pion["median_ms"], 3) if c["against"] else None,
            "stdout_sha256": rep["sha256"] if "stdout_normalizer" not in rep else None,
            "results": [entry(pion)] + [entry(r) for r in rep["results"] if r["name"] != "pion"],
        }
        comparisons.append(item)
    # libwebp timed alone where its pixels differ.
    for d in dirs:
        for name in sorted(os.listdir(d)):
            if name.startswith("webp_") and name.endswith("_libwebp.json"):
                with open(os.path.join(d, name)) as f:
                    rep = json.load(f)
                target = next(c for c in comparisons if c["id"] == name[: -len("_libwebp.json")])
                e = entry(rep["results"][0])
                e["name"] = "libwebp_different_pixels"
                target["results"].append(e)
    sizes = {}
    for d in dirs:
        log = os.path.join(d, "run.log")
        if os.path.exists(log):
            for line in open(log):
                if line.startswith("webp encode size "):
                    _, _, _, n, path = line.split()
                    sizes[os.path.basename(path)[: -len(".webp")]] = int(n)
    if sizes:
        for c in comparisons:
            if c["id"].startswith("webp_encode_"):
                c["encode_sizes"] = {"pion_bytes": sizes["pion"], "libwebp_bytes": sizes["libwebp_" + c["id"][-2:]]}
    doc = {
        "suite": "packages",
        "pion_commit": env["pion_commit"],
        "pion_packages_commit": env["pion_packages_commit"],
        "date": env["date"],
        "method": {
            "warmup_rounds": 1,
            "timed_rounds": rounds,
            "interleaved": True,
            "statistic": "whole-process wall ms over the timed rounds (median_ms, min_ms, max_ms); pion_speedup is the baseline's median_ms over Pion's, above 1 when Pion is faster",
        },
        "host": {
            "cpu": env["cpu"],
            "cores": int(env["cores"]),
            "os": env["os"],
            # One value per run directory (the comparisons were measured in that many sittings).
            "load_1min_start": [run_loads(d)[0] for d in dirs],
            "load_1min_end": [run_loads(d)[1] for d in dirs],
        },
        "toolchains": {
            k: v
            for k, v in (
                ("pion", env.get("pionc")),
                ("rust", env.get("rustc")),
                ("cc", env.get("cc")),
                ("go", next((e["go"] for e in envs if e.get("go", "none") != "none"), None)),
                ("node", next((e["node"] for e in envs if e.get("node", "none") != "none"), None)),
                ("libwebp", next((e["libwebp"] for e in envs if e.get("libwebp", "none") != "none"), None)),
            )
            if v
        },
        "comparisons": comparisons,
        "skipped": skipped,
    }
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "w") as f:
        json.dump(doc, f, indent=2)
        f.write("\n")
    repo_root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    subprocess.run(
        [sys.executable, os.path.join(repo_root, "scripts", "bench-tables.py"), "--stamp-hashes", out_path, "--suite", "packages"],
        check=True,
    )
    print(f"{len(comparisons)} comparisons, {len(skipped)} skipped" + (": " + ", ".join(skipped) if skipped else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
