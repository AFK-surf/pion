#!/usr/bin/env python3
"""Renders the benchmark tables of README.md and benchmarks/README.md from benchmarks/results/*.json.

    python3 scripts/bench-tables.py --write                                   # after replacing a results file with a new run
    python3 scripts/bench-tables.py --check                                   # self-test + checksum + freshness + table check (CI)
    python3 scripts/bench-tables.py --check-freshness                         # checksum + workload_hashes freshness checks only
    python3 scripts/bench-tables.py --stamp-hashes <res> [--suite <s>] [paths] # record SHA-256 workload_hashes in a results JSON
    python3 scripts/bench-tables.py --self-test                               # fast in-memory / tempdir self-test

A table lives between `<!-- bench-table:NAME -->` and `<!-- /bench-table -->`; everything between
the two markers is generated, so a number in a table cannot drift from the results file. The prose
around the tables is written by hand: reread it whenever --write changes a table.
Python 3 standard library only.
"""
import hashlib
import io
import json
import os
import re
import sys
import tempfile
import time
from contextlib import redirect_stdout

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RESULTS = os.path.join(ROOT, "benchmarks", "results")
FILES = ["README.md", os.path.join("benchmarks", "README.md")]
CLASSIC_FILES = ("classic.linux-x86_64.json", "classic.linux-x86_64.zen4.json")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")

LANGS = ["c", "moonbit", "zig", "rust", "go", "pion"]
LANG_HEAD = {
    "c": "C (`-O2`)",
    "moonbit": "MoonBit",
    "zig": "Zig (`-OReleaseFast`)",
    "rust": "Rust (`-O`)",
    "go": "Go",
    "pion": "**Pion**",
}
BENCHES = [
    "nbody",
    "binarytrees",
    "spectralnorm",
    "fannkuchredux",
    "mandelbrot_1t",
    "mandelbrot_4t",
    "hashmap_str",
    "hello_startup",
]
COMPILE_HEAD = {
    "c": "C (`make -j8`)",
    "moonbit": "MoonBit",
    "zig": "Zig",
    "rust": "Rust (`cargo`)",
    "go": "Go",
    "pion": "**Pion**",
}
SERVER_HEAD = {
    "pion": "**Pion** (std `http` + `net`, event loop per worker)",
    "rust": "Rust (`tokio` + `hyper` 1.x + `serde_json`)",
    "go": "Go (`net/http` + `encoding/json`)",
}
SERVER_HEAD_SHORT = {"pion": "**Pion**", "rust": "Rust (`tokio` + `hyper`)", "go": "Go (`net/http`)"}


def load(name):
    with open(os.path.join(RESULTS, name)) as f:
        return json.load(f)


def ms(v):
    return f"{v:,.2f}"


def size(n):
    """Bytes as KB below 1 MiB, else MB (binary units, as everywhere in the READMEs)."""
    if n < 1024 * 1024:
        return f"{n / 1024:.1f} KB"
    return f"{n / 1024 / 1024:.2f} MB"


def bold(text, yes):
    return f"**{text}**" if yes else text


def table(head, align, rows):
    out = ["| " + " | ".join(head) + " |", "|" + "|".join(align) + "|"]
    out += ["| " + " | ".join(r) + " |" for r in rows]
    return "\n".join(out)


def classic_exec(classic):
    return {(e["bench"], e["lang"]): e for e in classic["execution"]}


def lang_table(classic, cell, label=None):
    """One row per benchmark, one column per language; `best` is the row's fastest round."""
    ex = classic_exec(classic)
    rows = []
    for b in BENCHES:
        best = min(ex[(b, l)]["min_ms"] for l in LANGS if ex[(b, l)]["min_ms"] is not None)
        name = f"`{b}`" + (f" {label[b]}" if label and b in label else "")
        rows.append([name] + [cell(ex[(b, l)], best) for l in LANGS])
    return table(["Benchmark"] + [LANG_HEAD[l] for l in LANGS], ["---"] + ["---:"] * len(LANGS), rows)


def render_classic_best(classic, http):
    def cell(e, best):
        if e["min_ms"] is None:
            return "N/A (1T)"
        return bold(ms(e["min_ms"]), e["min_ms"] == best)

    return lang_table(classic, cell, {"hello_startup": "(process start to exit)"})


def render_classic_full(classic, http):
    def cell(e, best):
        if e["min_ms"] is None:
            return "N/A (1T)"
        return f"{bold(ms(e['min_ms']), e['min_ms'] == best)} ({ms(e['median_ms'])} / {ms(e['max_ms'])})"

    return lang_table(classic, cell)


def render_classic_rss(classic, http):
    def cell(e, best):
        return "N/A" if e["peak_rss_mb"] is None else f"{e['peak_rss_mb']:.2f}"

    return lang_table(classic, cell)


# The kernels were timed on two x86_64 hosts; Pion's distance from C differs between them.
VS_C_HOSTS = [
    ("classic.linux-x86_64.json", "Xeon 2.2 GHz, clang 18"),
    ("classic.linux-x86_64.zen4.json", "Ryzen 7 7700, clang 19"),
]


def render_classic_vs_c(classic, http):
    """Pion's fastest round over C's, per kernel, on each host of VS_C_HOSTS."""
    runs = [(label, classic_exec(load(name))) for name, label in VS_C_HOSTS]
    head = ["Benchmark"]
    for label, _ in runs:
        head += [f"C ms ({label})", "Pion ms", "Pion / C"]
    rows = []
    for b in BENCHES:
        row = [f"`{b}`"]
        for _, ex in runs:
            c, pion = ex[(b, "c")]["min_ms"], ex[(b, "pion")]["min_ms"]
            row += [ms(c), ms(pion), bold(f"{pion / c:.2f}×", pion < c)]
        rows.append(row)
    return table(head, ["---"] + ["---:"] * (3 * len(runs)), rows)


# One row per package in the root README: (comparison id, what it does, who it is against,
# which result is the opponent). benchmarks/README.md lists every comparison in full.
PACKAGE_HEADLINES = [
    ("json5_parse", "parse JSON5 into a tree", "Rust `json5` + `serde_json`", None),
    ("sql_parse", "parse PostgreSQL statements", "Rust `sqlparser`", None),
    ("fts_10000_20", "index 10,000 documents, 600 ranked queries", "SQLite FTS5 (C)", None),
    ("useg_multilingual", "grapheme / word / sentence boundaries", "Rust `unicode-segmentation`", None),
    ("html_parse", "parse HTML into a tree", "Rust `html5ever` (`scraper`)", None),
    ("html_sanitize", "sanitize user HTML", "Rust `ammonia`", None),
    ("css_tree_design_system", "parse CSS into a rule tree", "a tree built on Rust `cssparser`", None),
    ("markdown_html", "Markdown to HTML", "Rust `pulldown-cmark`", None),
    ("gif_anim", "decode and composite a GIF animation", "Go `image/gif`", None),
    ("webp_vp8l_512x512", "decode a lossless WebP", "libwebp (C)", "libwebp"),
    ("texmath_mathcore", "TeX math to MathML", "Rust `math-core`", None),
    ("wgsl", "compile WGSL to MSL and GLSL", "Rust `naga`", None),
]
PACKAGE_NAMES = {
    "rust_sqlparser_mimalloc": "with mimalloc",
    "sqlite_fts5_rank": "`ORDER BY rank`",
    "go_net_html": "Go `x/net/html`",
    "libwebp": "libwebp (C)",
    "libwebp_different_pixels": "libwebp (C), different pixels",
}


def package_ratio(c, pion, other):
    """Pion's median over the other's, bold when Pion is faster, with what makes the pair unequal."""
    ratio = pion["median_ms"] / other["median_ms"]
    marks = []
    if not c["equal_work"]:
        marks.append("not the same work")
    if not c["native_counterpart"]:
        marks.append("not a native counterpart")
    return bold(f"{ratio:.2f}×", round(ratio, 2) < 1) + (" (" + ", ".join(marks) + ")" if marks else "")


def render_packages(classic, http):
    doc = load("packages.linux-x86_64.json")
    rows = []
    for c in doc["comparisons"]:
        if not c["against"]:
            continue
        pion, base = c["results"][0], next(r for r in c["results"] if r["name"] == c["baseline"])
        others = "; ".join(
            f"{PACKAGE_NAMES.get(r['name'], '`' + r['name'] + '`')} {ms(r['median_ms'])}"
            for r in c["results"][1:]
            if r["name"] != c["baseline"]
        )
        rows.append(
            [
                f"`{c['package']}`",
                c["workload"],
                c["against"],
                ms(pion["median_ms"]),
                ms(base["median_ms"]),
                package_ratio(c, pion, base),
                others or "—",
            ]
        )
    head = ["Package", "Workload", "Against", "Pion ms", "Its ms", "Pion time / its", "Also timed (ms)"]
    return table(head, ["---", "---", "---", "---:", "---:", "---", "---"], rows)


def render_packages_short(classic, http):
    doc = load("packages.linux-x86_64.json")
    by_id = {c["id"]: c for c in doc["comparisons"]}
    rows = []
    for cid, what, against, opponent in PACKAGE_HEADLINES:
        c = by_id[cid]
        pion = c["results"][0]
        other = next(r for r in c["results"] if r["name"] == (opponent or c["baseline"]))
        rows.append(
            [f"`{c['package']}`", what, against, ms(pion["median_ms"]), ms(other["median_ms"]), package_ratio(c, pion, other)]
        )
    head = ["Package", "What", "Against", "Pion ms", "Its ms", "Pion time / its"]
    return table(head, ["---", "---", "---", "---:", "---:", "---"], rows)


CI_LOOP_NAMES = {
    "semver": ("`semver`", "`semver` 1.0.28"),
    "url": ("`url`", "`url` 2.5.9"),
    "toml_rs": ("`toml`", "`toml` 1.2.2"),
    "markdown": ("`markdown`", "`pulldown-cmark` 0.13.1"),
    "unicode_segment": ("`unicode_segment`", "`unicode-segmentation` 1.12.0"),
    "csv": ("`csv`", "`csv` 1.4.0 (cargo 1.98.1)"),
    "glob": ("`glob`", "`globset` 0.4.18"),
    "toml_go": ("`toml`", "Go `BurntSushi/toml` v1.4.0 (`go test`)"),
}


def secs(v):
    return f"{v:,.2f} s" if v >= 1 else f"{v * 1000:,.0f} ms"


def times(pion, other):
    return f"{secs(pion)} / {secs(other)}"


def render_ci_loop_semver(classic, http):
    h = load("ci-loop.linux-x86_64.json")["headline"]
    rows = []
    for label, key in (("Build and run the tests, empty cache", "clean_build_and_test_s"),
                       ("The same after a one-line change", "after_one_line_change_s"),
                       ("Build the tests only, empty cache", "build_only_s")):
        pv, cv = h[key]["pion"], h[key]["cargo"]
        rows.append([label, secs(pv), secs(cv), f"{cv / pv:.1f}×"])
    pb, cb = h["build_bytes"]["pion"], h["build_bytes"]["cargo"]
    rows.append(["Build products left on disk", size(pb), size(cb), f"{cb / pb:.0f}×"])
    return table(["`semver`, same tests", "Pion", "`cargo test`", "cargo / Pion"], ["---", "---:", "---:", "---:"], rows)


def render_ci_loop(classic, http):
    doc = load("ci-loop.linux-x86_64.json")
    rows = {r["id"]: r for r in doc["per_library"]["pairs"]}
    out = []
    for i in ["semver", "url", "toml_rs", "markdown", "unicode_segment", "csv", "glob", "toml_go"]:
        r = rows[i]
        p, o = r["pion"], r["other"]
        name, against = CI_LOOP_NAMES[i]
        out.append([name, against, f"{p['tests']} / {o['tests']}", times(p["build_only_cold"]["median_s"], o["build_only_cold"]["median_s"]),
                    times(p["cold"]["median_s"], o["cold"]["median_s"]), times(p["edit"]["median_s"], o["edit"]["median_s"]),
                    f"{size(p['build_bytes_cold'])} / {size(o['build_bytes_cold'])}"])
    for key, label in (("rust_7", "**Total, the 7 Rust libraries**"), ("rust_6_without_unicode_segment", "Total without `unicode_segment`")):
        t = doc["totals"][key]
        out.append([label, "", "", times(t["build_only_cold"]["pion"], t["build_only_cold"]["cargo"]), times(t["cold"]["pion"], t["cold"]["cargo"]),
                    times(t["edit"]["pion"], t["edit"]["cargo"]), f"{size(t['build_bytes']['pion'])} / {size(t['build_bytes']['cargo'])}"])
    head = ["Package", "Against", "Tests (Pion / its)", "Build tests only", "Build + run tests", "After a one-line change", "Build products"]
    return table(head, ["---", "---", "---:", "---:", "---:", "---:", "---:"], out)


CI_RUN_NAMES = {"semver": "`semver` 0.2.0 / `semver` 1.0.28", "toml": "`toml` / `toml` 1.2.2",
                "glob": "`glob` / `globset` 0.4.22", "unicode_segment": "`unicode_segment` / `unicode-segmentation` 1.12.0"}


def ci_loop_run_rows(like):
    doc = load("ci-loop.linux-x86_64.json")["run_like_for_like"]
    out = []
    for r in doc["pairs"]:
        if r["like_for_like"] != like:
            continue
        for w in r["runs"]:
            pv, rv = w["pion_release"]["median_s"], w["rust_release"]["median_s"]
            out.append([CI_RUN_NAMES[r["id"]], w["name"], secs(pv), secs(rv), f"{rv / pv:.2f}×"])
    return table(["Pion / Rust library", "Workload", "Pion (`--release`)", "Rust (`--release`)", "Rust time / Pion time"],
                 ["---", "---", "---:", "---:", "---:"], out)


def render_ci_loop_run(classic, http):
    return ci_loop_run_rows(True)


def render_ci_loop_run_design(classic, http):
    return ci_loop_run_rows(False)


V2_BENCHES = ["json_query", "bytecode_vm", "mt_log_pipeline_1t", "mt_log_pipeline_4t"]
V2_HEAD = {"c": "C (`-O2`)", "moonbit": "MoonBit", "zig": "Zig", "rust": "Rust", "go": "Go", "pion": "**Pion**"}


def render_v2_sizes(classic, http):
    v2 = load("v2-sizes.darwin-arm64.json")
    total = {l: sum(s["stripped_bytes"] for s in v2["binary_sizes"] if s["lang"] == l) for l in LANGS}
    rss = {(r["bench"], r["lang"]): r["peak_rss_mb"] for r in v2["peak_rss"]}
    rows = [
        ["3 binaries total (stripped)"]
        + [bold(f"{size(total[l])} ({total[l]:,} B)", total[l] == min(total.values())) for l in LANGS]
    ]
    for b in V2_BENCHES:
        vals = [rss[(b, l)] for l in LANGS if rss[(b, l)] is not None]
        rows.append(
            [f"`{b}` peak RSS"]
            + [
                "N/A (1T)" if rss[(b, l)] is None else bold(f"{rss[(b, l)]:.2f} MB", rss[(b, l)] == min(vals))
                for l in LANGS
            ]
        )
    return table([""] + [V2_HEAD[l] for l in LANGS], ["---"] + ["---:"] * len(LANGS), rows)


def render_compile_10k(classic, http):
    sizes = {}
    for s in classic["binary_sizes"]:
        sizes.setdefault(s["lang"], {})[s["bench"]] = s
    comp = {c["lang"]: c for c in classic["compile_10k_loc_20_pkg"]}
    best_cold = min(c["cold_ms"] for c in comp.values())
    best_incr = min(c["incr_1line_ms"] for c in comp.values())

    def pair(d, s):
        # One unit for the pair when both sides share it: "42.3 / 34.6 KB".
        a, b = size(d), size(s)
        if a[-2:] == b[-2:]:
            return f"{a[:-3]} / {b}"
        return f"{a} / {b}"

    rows = []
    for l in LANGS:
        sz = sizes[l]
        tot_d = sum(v["default_bytes"] for k, v in sz.items() if k != "hello")
        tot_s = sum(v["stripped_bytes"] for k, v in sz.items() if k != "hello")
        c = comp.get(l)
        if c:
            cols = [
                bold(ms(c["cold_ms"]), c["cold_ms"] == best_cold),
                bold(ms(c["incr_1line_ms"]), c["incr_1line_ms"] == best_incr),
                bold(f"{c['worktree_cache_bytes'] / 1048576:.2f} MB", c["worktree_cache_bytes"] == 0),
                size(c["global_cas_bytes"]) if c["global_cas_bytes"] else "0",
            ]
        else:
            cols = ["—"] * 4
        rows.append(
            [COMPILE_HEAD[l]]
            + cols
            + [pair(sz["hello"]["default_bytes"], sz["hello"]["stripped_bytes"]), pair(tot_d, tot_s)]
        )
    head = [
        "Language",
        "Cold (ms)",
        "1-Line Body Edit (ms)",
        "Worktree Cache",
        "Global CAS",
        "`hello` (def / strip)",
        "6-Bench Total (def / strip)",
    ]
    return table(head, ["---"] + ["---:"] * 6, rows)


def http_rows(http, head_names, columns):
    servers = http["servers"]
    best = {
        "qps": max(s["qps"] for s in servers),
        "p50_ms": min(s["p50_ms"] for s in servers),
        "p99_ms": min(s["p99_ms"] for s in servers),
        "peak_rss_mb": min(s["peak_rss_mb"] for s in servers),
        "server_cpu_us_per_request": min(s["server_cpu_us_per_request"] for s in servers),
        "stripped_bytes": min(s["stripped_bytes"] for s in servers),
        "clean_build_ms": min(s["clean_build_ms"] for s in servers),
    }
    fmt = {
        "qps": lambda s: f"{s['qps']:,}",
        # Latencies are shown as stored (3 decimals): rounding them again could move the last digit.
        "p50_ms": lambda s: f"{s['p50_ms']:.3f}",
        "p99_ms": lambda s: f"{s['p99_ms']:.3f}",
        "peak_rss_mb": lambda s: f"{s['peak_rss_mb']:.2f}",
        "server_cpu_us_per_request": lambda s: f"{s['server_cpu_us_per_request']:.2f}",
        "stripped_bytes": lambda s: size(s["stripped_bytes"]),
        "clean_build_ms": lambda s: f"{s['clean_build_ms']:,}",
    }
    rows = []
    for s in servers:
        row = [head_names[s["lang"]]]
        for col, spread in columns:
            text = bold(fmt[col](s), s[col] == best[col])
            if spread:
                text += f" ({s['qps_min']:,}–{s['qps_max']:,})"
            row.append(text)
        rows.append(row)
    return rows


def render_http_service(classic, http):
    cols = [
        ("qps", True),
        ("p50_ms", False),
        ("p99_ms", False),
        ("peak_rss_mb", False),
        ("server_cpu_us_per_request", False),
        ("stripped_bytes", False),
        ("clean_build_ms", False),
    ]
    head = [
        "Server",
        "Requests/s (min–max)",
        "P50 (ms)",
        "P99 (ms)",
        "Peak RSS (MB)",
        "Server CPU per request (µs)",
        "Stripped binary",
        "Clean build (ms)",
    ]
    return table(head, ["---"] + ["---:"] * 7, http_rows(http, SERVER_HEAD, cols))


def render_http_service_short(classic, http):
    cols = [
        ("qps", False),
        ("p50_ms", False),
        ("p99_ms", False),
        ("peak_rss_mb", False),
        ("stripped_bytes", False),
        ("clean_build_ms", False),
    ]
    head = ["Server", "Requests/s", "P50 (ms)", "P99 (ms)", "Peak RSS (MB)", "Stripped binary", "Clean build (ms)"]
    return table(head, ["---"] + ["---:"] * 6, http_rows(http, SERVER_HEAD_SHORT, cols))


RENDER = {
    "ci-loop": render_ci_loop,
    "ci-loop-run": render_ci_loop_run,
    "ci-loop-run-design": render_ci_loop_run_design,
    "ci-loop-semver": render_ci_loop_semver,
    "classic-best": render_classic_best,
    "classic-full": render_classic_full,
    "classic-rss": render_classic_rss,
    "classic-vs-c": render_classic_vs_c,
    "compile-10k": render_compile_10k,
    "http-service": render_http_service,
    "http-service-short": render_http_service_short,
    "packages": render_packages,
    "packages-short": render_packages_short,
    "v2-sizes": render_v2_sizes,
}

BLOCK = re.compile(r"(<!-- bench-table:([a-z0-9-]+) -->\n)(.*?)(<!-- /bench-table -->)", re.S)

TABLE_SOURCES = {
    "ci-loop": ("ci-loop.linux-x86_64.json",),
    "ci-loop-run": ("ci-loop.linux-x86_64.json",),
    "ci-loop-run-design": ("ci-loop.linux-x86_64.json",),
    "ci-loop-semver": ("ci-loop.linux-x86_64.json",),
    "classic-best": ("classic.linux-x86_64.json",),
    "classic-full": ("classic.linux-x86_64.json",),
    "classic-rss": ("classic.linux-x86_64.json",),
    "classic-vs-c": ("classic.linux-x86_64.json", "classic.linux-x86_64.zen4.json"),
    "compile-10k": ("classic.linux-x86_64.json",),
    "http-service": ("http-service.linux-x86_64.json",),
    "http-service-short": ("http-service.linux-x86_64.json",),
    "packages": ("packages.linux-x86_64.json",),
    "packages-short": ("packages.linux-x86_64.json",),
    "v2-sizes": ("v2-sizes.darwin-arm64.json",),
}
TABLE_SOURCE_FILES = frozenset(src for srcs in TABLE_SOURCES.values() for src in srcs)

CLASSIC_SOURCE_BENCHES = (
    "hello",
    "nbody",
    "binarytrees",
    "spectralnorm",
    "fannkuchredux",
    "mandelbrot_mt",
    "hashmap_str",
)
V2_SOURCE_BENCHES = ("json_query", "bytecode_vm", "mt_log_pipeline")

_V2_WORKLOAD_SPECS = tuple(
    sorted(
        [
            "scripts/bench-v2-exec.sh",
            "benchmarks/tools/bench_measure.c",
            "benchmarks/v2/tools/gen_v2_data.c",
            "benchmarks/v2/moonbit/moon.mod",
            "benchmarks/v2/moonbit/src/bytecode_vm/main.mbt",
            "benchmarks/v2/moonbit/src/bytecode_vm/moon.pkg",
            "benchmarks/v2/moonbit/src/json_query/host.c",
            "benchmarks/v2/moonbit/src/json_query/main.mbt",
            "benchmarks/v2/moonbit/src/json_query/moon.pkg",
            "benchmarks/v2/moonbit/src/mt_log_pipeline/host.c",
            "benchmarks/v2/moonbit/src/mt_log_pipeline/main.mbt",
            "benchmarks/v2/moonbit/src/mt_log_pipeline/moon.pkg",
        ]
        + [
            p
            for b in V2_SOURCE_BENCHES
            for p in (
                f"benchmarks/v2/c/{b}.c",
                f"benchmarks/v2/go/{b}.go",
                f"benchmarks/v2/pion/{b}.pion",
                f"benchmarks/v2/rust/{b}.rs",
                f"benchmarks/v2/zig/{b}.zig",
            )
        ]
    )
)

# Authoritative repo-relative workload sources, drivers, and measurement/assembly
# scripts for each benchmark suite. Generated result JSONs stamp SHA-256 digests
# for these files, and check_freshness() enforces them on non-historical results.
SUITE_WORKLOAD_SPECS = {
    "classic": tuple(
        sorted(
            [
                "scripts/bench.sh",
                "benchmarks/tools/bench_measure.c",
                "benchmarks/tools/gen_compile_bench.c",
                "benchmarks/moonbit/moon.mod",
            ]
            + [
                p
                for b in CLASSIC_SOURCE_BENCHES
                for p in (
                    f"benchmarks/c/{b}.c",
                    f"benchmarks/go/{b}.go",
                    f"benchmarks/pion/{b}.pion",
                    f"benchmarks/rust/{b}.rs",
                    f"benchmarks/zig/{b}.zig",
                    f"benchmarks/moonbit/src/{b}/main.mbt",
                    f"benchmarks/moonbit/src/{b}/moon.pkg",
                )
            ]
        )
    ),
    "http_service": (
        "benchmarks/http_service/go/go.mod",
        "benchmarks/http_service/go/main.go",
        "benchmarks/http_service/rust/Cargo.lock",
        "benchmarks/http_service/rust/Cargo.toml",
        "benchmarks/http_service/rust/src/main.rs",
        "benchmarks/tools/bench_measure.c",
        "examples/http_event_server/bench_c1000.c",
        "examples/http_event_server/pion.toml",
        "examples/http_event_server/src/kv.pion",
        "examples/http_event_server/src/main.pion",
        "scripts/bench-http-service.sh",
    ),
    "packages": (
        "benchmarks/packages/assemble.py",
        "benchmarks/packages/libwebp_decode_bench.c",
        "scripts/bench-packages.sh",
    ),
    "ci_loop": (
        "benchmarks/ci_loop/assemble.py",
        "benchmarks/ci_loop/deps.py",
        "benchmarks/ci_loop/gate.sh",
        "benchmarks/ci_loop/loop.py",
        "benchmarks/ci_loop/same_program.py",
        "benchmarks/ci_loop/scale.py",
    ),
    "v2_sizes": _V2_WORKLOAD_SPECS,
    "v2_exec": _V2_WORKLOAD_SPECS,
    "v2_compile": (
        "benchmarks/tools/bench_measure.c",
        "benchmarks/v2/tools/gen_scale50k.c",
        "scripts/bench-v2-compile.sh",
    ),
    "cli_rosetta": (
        "benchmarks/cli_rosetta/SPEC.md",
        "benchmarks/cli_rosetta/c/relman_min.c",
        "benchmarks/cli_rosetta/check.py",
        "benchmarks/cli_rosetta/go_cobra/common.go",
        "benchmarks/cli_rosetta/go_cobra/go.mod",
        "benchmarks/cli_rosetta/go_cobra/go.sum",
        "benchmarks/cli_rosetta/go_cobra/main.go",
        "benchmarks/cli_rosetta/go_flag/common.go",
        "benchmarks/cli_rosetta/go_flag/go.mod",
        "benchmarks/cli_rosetta/go_flag/main.go",
        "benchmarks/cli_rosetta/launch.c",
        "benchmarks/cli_rosetta/pion_argp/pion.lock",
        "benchmarks/cli_rosetta/pion_argp/pion.toml",
        "benchmarks/cli_rosetta/pion_argp/src/main.pion",
        "benchmarks/cli_rosetta/pion_lex/pion.lock",
        "benchmarks/cli_rosetta/pion_lex/pion.toml",
        "benchmarks/cli_rosetta/pion_lex/src/main.pion",
        "benchmarks/cli_rosetta/pion_noargs/pion.toml",
        "benchmarks/cli_rosetta/pion_noargs/src/main.pion",
        "benchmarks/cli_rosetta/pion_small/pion.lock",
        "benchmarks/cli_rosetta/pion_small/pion.toml",
        "benchmarks/cli_rosetta/pion_small/src/main.pion",
        "benchmarks/cli_rosetta/ref/c/args.c",
        "benchmarks/cli_rosetta/ref/c/hello.c",
        "benchmarks/cli_rosetta/ref/c/https.c",
        "benchmarks/cli_rosetta/ref/go_cobra/go.mod",
        "benchmarks/cli_rosetta/ref/go_cobra/go.sum",
        "benchmarks/cli_rosetta/ref/go_cobra/main.go",
        "benchmarks/cli_rosetta/ref/go_flag/go.mod",
        "benchmarks/cli_rosetta/ref/go_flag/main.go",
        "benchmarks/cli_rosetta/ref/go_hello/go.mod",
        "benchmarks/cli_rosetta/ref/go_hello/main.go",
        "benchmarks/cli_rosetta/ref/go_http/go.mod",
        "benchmarks/cli_rosetta/ref/go_http/main.go",
        "benchmarks/cli_rosetta/ref/pion_args/pion.lock",
        "benchmarks/cli_rosetta/ref/pion_args/pion.toml",
        "benchmarks/cli_rosetta/ref/pion_args/src/main.pion",
        "benchmarks/cli_rosetta/ref/pion_hello/pion.toml",
        "benchmarks/cli_rosetta/ref/pion_hello/src/main.pion",
        "benchmarks/cli_rosetta/ref/pion_https/pion.toml",
        "benchmarks/cli_rosetta/ref/pion_https/src/main.pion",
        "benchmarks/cli_rosetta/ref/rust_clap/Cargo.lock",
        "benchmarks/cli_rosetta/ref/rust_clap/Cargo.toml",
        "benchmarks/cli_rosetta/ref/rust_clap/src/main.rs",
        "benchmarks/cli_rosetta/ref/rust_hello/Cargo.lock",
        "benchmarks/cli_rosetta/ref/rust_hello/Cargo.toml",
        "benchmarks/cli_rosetta/ref/rust_hello/src/main.rs",
        "benchmarks/cli_rosetta/ref/rust_lexopt/Cargo.lock",
        "benchmarks/cli_rosetta/ref/rust_lexopt/Cargo.toml",
        "benchmarks/cli_rosetta/ref/rust_lexopt/src/main.rs",
        "benchmarks/cli_rosetta/ref/rust_minreq/Cargo.lock",
        "benchmarks/cli_rosetta/ref/rust_minreq/Cargo.toml",
        "benchmarks/cli_rosetta/ref/rust_minreq/src/main.rs",
        "benchmarks/cli_rosetta/ref/rust_ureq/Cargo.lock",
        "benchmarks/cli_rosetta/ref/rust_ureq/Cargo.toml",
        "benchmarks/cli_rosetta/ref/rust_ureq/src/main.rs",
        "benchmarks/cli_rosetta/ref/zig/args.zig",
        "benchmarks/cli_rosetta/ref/zig/hello.zig",
        "benchmarks/cli_rosetta/ref/zig/https.zig",
        "benchmarks/cli_rosetta/run.py",
        "benchmarks/cli_rosetta/rust_clap/Cargo.lock",
        "benchmarks/cli_rosetta/rust_clap/Cargo.toml",
        "benchmarks/cli_rosetta/rust_clap/src/main.rs",
        "benchmarks/cli_rosetta/rust_lexopt/Cargo.lock",
        "benchmarks/cli_rosetta/rust_lexopt/Cargo.toml",
        "benchmarks/cli_rosetta/rust_lexopt/src/main.rs",
        "benchmarks/cli_rosetta/zig/main.zig",
        "examples/relman-min/pion.lock",
        "examples/relman-min/pion.toml",
        "examples/relman-min/src/main.pion",
    ),
}

RESULT_PREFIX_SUITES = (
    ("classic.", "classic"),
    ("http-service.", "http_service"),
    ("packages.", "packages"),
    ("ci-loop.", "ci_loop"),
    ("v2-sizes.", "v2_sizes"),
    ("v2-exec-", "v2_exec"),
    ("v2-compile-", "v2_compile"),
    ("cli-rosetta-", "cli_rosetta"),
)


def suite_for_result(name, doc):
    suite = doc.get("suite")
    if isinstance(suite, str) and suite in SUITE_WORKLOAD_SPECS:
        return suite
    for prefix, mapped in RESULT_PREFIX_SUITES:
        if name.startswith(prefix):
            return mapped
    return None


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def safe_rel_path(rel, root_dir):
    if not isinstance(rel, str) or not rel or os.path.isabs(rel) or "\\" in rel:
        return None
    parts = rel.split("/")
    if any(p in ("", ".", "..") for p in parts):
        return None
    root_abs = os.path.realpath(root_dir)
    full = os.path.realpath(os.path.join(root_dir, *parts))
    if full != root_abs and not full.startswith(root_abs + os.sep):
        return None
    return full


def check_checksums(results_dir=RESULTS, names=CLASSIC_FILES):
    """Ensure every benchmark's non-empty language checksums agree within each classic file."""
    errs = []
    for name in names:
        path = os.path.join(results_dir, name)
        with open(path, encoding="utf-8") as f:
            doc = json.load(f)
        by_bench = {}
        for e in doc.get("execution", []):
            cs = e.get("checksum")
            if cs is None or (isinstance(cs, str) and cs == ""):
                continue
            by_bench.setdefault(e["bench"], []).append((e["lang"], cs))
        for bench, entries in by_bench.items():
            uniq = {(type(cs).__name__, cs) for _, cs in entries}
            if len(uniq) > 1:
                detail = ", ".join(f"{lang}={cs!r}" for lang, cs in entries)
                errs.append(f"bench-tables: {name}: checksum mismatch for `{bench}`: {detail}")
    return errs


def check_freshness(results_dir=RESULTS, root_dir=ROOT):
    """Enforce workload_hashes freshness for non-historical results/*.json files."""
    errs = []
    historical = {}
    for name in sorted(os.listdir(results_dir)):
        if not name.endswith(".json"):
            continue
        path = os.path.join(results_dir, name)
        with open(path, encoding="utf-8") as f:
            doc = json.load(f)
        if not isinstance(doc, dict):
            continue
        hist = doc.get("historical", False)
        if not isinstance(hist, bool):
            errs.append(f"bench-tables: {name}: `historical` must be a bool (got {hist!r})")
            hist = False
        reason = doc.get("stale_reason", "")
        if not isinstance(reason, str):
            errs.append(f"bench-tables: {name}: `stale_reason` must be a string (got {reason!r})")
            reason = ""
        if hist:
            historical[name] = reason
        suite = suite_for_result(name, doc)
        required = SUITE_WORKLOAD_SPECS.get(suite, ()) if suite else ()
        is_tracked = name in TABLE_SOURCE_FILES or bool(required)
        wh = doc.get("workload_hashes")
        if wh is None:
            if not hist and is_tracked:
                errs.append(
                    f"bench-tables: {name}: missing required `workload_hashes` "
                    '(rerun the benchmark suite to bind source hashes, or mark it "historical": true)'
                )
            continue
        if not isinstance(wh, dict):
            errs.append(f"bench-tables: {name}: `workload_hashes` must be an object mapping repo path to sha256")
            continue
        if not hist and is_tracked and not wh:
            errs.append(
                f"bench-tables: {name}: `workload_hashes` must be non-empty "
                '(rerun the benchmark suite to bind source hashes, or mark it "historical": true)'
            )
            continue
        if not hist and required:
            missing_req = [rel for rel in required if rel not in wh]
            if missing_req:
                sample = ", ".join(missing_req[:5])
                if len(missing_req) > 5:
                    sample += f", ... ({len(missing_req)} total)"
                errs.append(
                    f"bench-tables: {name}: `workload_hashes` missing required {suite} file(s): {sample}; "
                    'rerun the benchmark suite or mark it "historical": true'
                )
        drifted = []
        for rel, want in sorted(wh.items()):
            if not isinstance(want, str) or not SHA256_RE.match(want):
                errs.append(f"bench-tables: {name}: invalid sha256 for `{rel}`: {want!r}")
                continue
            full = safe_rel_path(rel, root_dir)
            if full is None:
                errs.append(f"bench-tables: {name}: unsafe workload_hashes path `{rel}`")
                continue
            if not os.path.isfile(full):
                drifted.append(f"{rel} (missing; recorded {want[:12]})")
                continue
            got = sha256_file(full)
            if got != want:
                drifted.append(f"{rel} (recorded {want[:12]} != current {got[:12]})")
        if drifted and not hist:
            errs.append(
                f"bench-tables: {name}: workload source changed ({'; '.join(drifted)}); "
                'rerun the benchmark or mark it "historical": true'
            )
    return errs, historical


def format_historical_note(name, historical):
    notes = []
    for src in TABLE_SOURCES.get(name, ()):
        if src in historical:
            reason = historical[src].strip()
            if reason:
                notes.append(f"> **Historical**: `{src}` — {reason}.")
            else:
                notes.append(f"> **Historical**: `{src}` (workload sources changed since this run).")
    return "\n".join(notes)


def render_block(name, classic, http, historical=None):
    global RESULTS
    body = RENDER[name](classic, http)
    if historical:
        note = format_historical_note(name, historical)
        if note:
            body += "\n" + note
    return body


def stamp_hashes(result_path, file_args=None, root_dir=ROOT, suite=None):
    with open(result_path, encoding="utf-8") as f:
        doc = json.load(f)
    if not isinstance(doc, dict):
        raise ValueError(f"{result_path}: root JSON value must be an object")
    if file_args:
        root_abs = os.path.realpath(root_dir)
        rels = []
        for raw in file_args:
            full = os.path.realpath(raw if os.path.isabs(raw) else os.path.join(root_dir, raw))
            if not full.startswith(root_abs + os.sep):
                raise ValueError(f"path outside repository root: {raw}")
            if not os.path.isfile(full):
                raise ValueError(f"workload file not found: {raw}")
            rels.append(os.path.relpath(full, root_abs).replace(os.sep, "/"))
    elif suite is not None:
        if suite not in SUITE_WORKLOAD_SPECS:
            raise ValueError(f"unknown suite {suite!r}; expected one of: {', '.join(sorted(SUITE_WORKLOAD_SPECS))}")
        rels = list(SUITE_WORKLOAD_SPECS[suite])
    elif isinstance(doc.get("workload_hashes"), dict) and doc["workload_hashes"]:
        rels = sorted(doc["workload_hashes"].keys())
    else:
        inferred = suite_for_result(os.path.basename(result_path), doc)
        if inferred is None:
            raise ValueError(f"{result_path}: no workload_hashes keys present and suite unknown; pass --suite or workload paths")
        rels = list(SUITE_WORKLOAD_SPECS[inferred])
    hashes = {}
    for rel in sorted(set(rels)):
        full = safe_rel_path(rel, root_dir)
        if full is None or not os.path.isfile(full):
            raise ValueError(f"invalid or missing workload file: {rel}")
        hashes[rel] = sha256_file(full)
    doc["workload_hashes"] = hashes
    tmp = result_path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(doc, f, indent=2)
        f.write("\n")
    os.replace(tmp, result_path)
    print(f"bench-tables: stamped {len(hashes)} workload hash(es) in {result_path}")
    return 0


def _write_json(path, obj):
    with open(path, "w", encoding="utf-8") as f:
        json.dump(obj, f, indent=2)
        f.write("\n")


def _sample_classic(checksum_override=None, extra=None):
    rows = []
    for b in BENCHES:
        for l in LANGS:
            cs = None if (b == "mandelbrot_4t" and l == "moonbit") else f"sum-{b}"
            if checksum_override and (b, l) == (checksum_override[0], checksum_override[1]):
                cs = checksum_override[2]
            rows.append({
                "bench": b,
                "lang": l,
                "min_ms": None if (b == "mandelbrot_4t" and l == "moonbit") else 10.0,
                "median_ms": None if (b == "mandelbrot_4t" and l == "moonbit") else 11.0,
                "max_ms": None if (b == "mandelbrot_4t" and l == "moonbit") else 12.0,
                "peak_rss_mb": None if (b == "mandelbrot_4t" and l == "moonbit") else 2.0,
                "checksum": cs,
            })
    doc = {"execution": rows}
    if extra:
        doc.update(extra)
    return doc


def _populate_suite_files(root_dir, suite):
    hashes = {}
    for rel in SUITE_WORKLOAD_SPECS[suite]:
        full = os.path.join(root_dir, *rel.split("/"))
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as f:
            f.write(f"// fixture {rel}\n")
        hashes[rel] = sha256_file(full)
    return hashes


def self_test(quiet=False):
    global RESULTS
    t0 = time.time()
    cases = 0
    saved_results = RESULTS
    try:
        # 0. Every path in SUITE_WORKLOAD_SPECS exists in the real repository.
        for suite, rels in sorted(SUITE_WORKLOAD_SPECS.items()):
            assert rels, f"empty SUITE_WORKLOAD_SPECS[{suite!r}]"
            for rel in rels:
                full = safe_rel_path(rel, ROOT)
                assert full is not None and os.path.isfile(full), (suite, rel)
        cases += 1

        with tempfile.TemporaryDirectory() as td:
            res = os.path.join(td, "benchmarks", "results")
            os.makedirs(res)
            classic_hashes = _populate_suite_files(td, "classic")
            nbody_rel = "benchmarks/c/nbody.c"
            src = os.path.join(td, *nbody_rel.split("/"))
            good_hash = classic_hashes[nbody_rel]
            c_path = os.path.join(res, "classic.linux-x86_64.json")
            z_path = os.path.join(res, "classic.linux-x86_64.zen4.json")

            # 1. Valid data (full classic workload_hashes, null checksum for 1T mandelbrot_4t) passes.
            _write_json(c_path, _sample_classic(extra={"suite": "classic", "workload_hashes": dict(classic_hashes)}))
            _write_json(z_path, _sample_classic(extra={"suite": "classic", "workload_hashes": dict(classic_hashes)}))
            errs = check_checksums(res)
            ferrs, hist = check_freshness(res, td)
            assert not errs and not ferrs and not hist, (errs, ferrs, hist)
            RESULTS = res
            rendered_ok = render_block("classic-best", load("classic.linux-x86_64.json"), {}, hist)
            assert "Historical" not in rendered_ok, rendered_ok
            cases += 1

            # 2. Cross-language checksum drift is rejected in both classic files.
            _write_json(z_path, _sample_classic(checksum_override=("nbody", "pion", "BAD-SUM"), extra={"suite": "classic", "workload_hashes": dict(classic_hashes)}))
            errs = check_checksums(res)
            assert len(errs) == 1 and "classic.linux-x86_64.zen4.json" in errs[0] and "nbody" in errs[0] and "pion='BAD-SUM'" in errs[0], errs
            _write_json(z_path, _sample_classic(extra={"suite": "classic", "workload_hashes": dict(classic_hashes)}))
            cases += 1

            # 3. Non-historical TABLE_SOURCES result missing workload_hashes (or empty {}) is rejected.
            _write_json(c_path, _sample_classic(extra={"suite": "classic"}))
            ferrs, _ = check_freshness(res, td)
            assert len(ferrs) == 1 and "missing required `workload_hashes`" in ferrs[0] and "classic.linux-x86_64.json" in ferrs[0], ferrs
            _write_json(c_path, _sample_classic(extra={"suite": "classic", "workload_hashes": {}}))
            ferrs, _ = check_freshness(res, td)
            assert len(ferrs) == 1 and "must be non-empty" in ferrs[0] and "classic.linux-x86_64.json" in ferrs[0], ferrs
            cases += 1

            # 4. Incomplete workload_hashes missing a required suite file is rejected.
            partial = dict(classic_hashes)
            partial.pop(nbody_rel)
            _write_json(c_path, _sample_classic(extra={"suite": "classic", "workload_hashes": partial}))
            ferrs, _ = check_freshness(res, td)
            assert len(ferrs) == 1 and "missing required classic file(s)" in ferrs[0] and nbody_rel in ferrs[0], ferrs
            cases += 1

            # 5. Drifted workload_hashes without historical=true is rejected for both classic files.
            _write_json(c_path, _sample_classic(extra={"suite": "classic", "workload_hashes": dict(classic_hashes)}))
            with open(src, "w", encoding="utf-8") as f:
                f.write("int main(void) { return 1; }\n")
            ferrs, hist = check_freshness(res, td)
            assert (
                len(ferrs) == 2
                and any("classic.linux-x86_64.json" in e and nbody_rel in e and "historical" in e for e in ferrs)
                and any("classic.linux-x86_64.zen4.json" in e and nbody_rel in e and "historical" in e for e in ferrs)
            ), ferrs
            cases += 1

            # 6. Unsafe traversal and missing workload path are rejected.
            with open(src, "w", encoding="utf-8") as f:
                f.write("// fixture benchmarks/c/nbody.c\n")
            bad_hashes = dict(classic_hashes)
            bad_hashes["../escape.c"] = good_hash
            bad_hashes["benchmarks/c/missing.c"] = good_hash
            _write_json(c_path, _sample_classic(extra={"suite": "classic", "workload_hashes": bad_hashes}))
            ferrs, _ = check_freshness(res, td)
            assert len(ferrs) == 2 and any("unsafe" in e for e in ferrs) and any("missing" in e for e in ferrs), ferrs
            cases += 1

            # 7. historical=true degrades cleanly (even without workload_hashes) and annotates only affected tables.
            _write_json(c_path, _sample_classic(extra={
                "suite": "classic",
                "historical": True,
                "stale_reason": "nbody.c changed after run",
            }))
            ferrs, hist = check_freshness(res, td)
            assert not ferrs and hist == {"classic.linux-x86_64.json": "nbody.c changed after run"}, (ferrs, hist)
            RESULTS = res
            rendered_hist = render_block("classic-best", load("classic.linux-x86_64.json"), {}, hist)
            rendered_vs_c = render_block("classic-vs-c", load("classic.linux-x86_64.json"), {}, hist)
            rendered_http_note = format_historical_note("http-service", hist)
            assert "> **Historical**: `classic.linux-x86_64.json` — nbody.c changed after run." in rendered_hist, rendered_hist
            assert "> **Historical**: `classic.linux-x86_64.json`" in rendered_vs_c, rendered_vs_c
            assert rendered_http_note == "", rendered_http_note
            cases += 1

            # 8. --stamp-hashes --suite refreshes full suite hashes in place and restores freshness.
            _write_json(c_path, _sample_classic(extra={"suite": "classic"}))
            with redirect_stdout(io.StringIO()):
                stamp_hashes(c_path, root_dir=td, suite="classic")
            ferrs, hist = check_freshness(res, td)
            assert not ferrs and not hist, (ferrs, hist)
            cases += 1

        # 9. Adversarial check against real benchmarks/results/classic.linux-x86_64.json:
        #    strip historical, bind real workload_hashes, mutate copied nbody.c -> must fail.
        with tempfile.TemporaryDirectory() as td:
            res = os.path.join(td, "benchmarks", "results")
            os.makedirs(res)
            with open(os.path.join(saved_results, "classic.linux-x86_64.json"), encoding="utf-8") as f:
                real_classic = json.load(f)
            real_classic.pop("historical", None)
            real_classic.pop("stale_reason", None)
            real_classic.pop("workload_hashes", None)
            real_hashes = {}
            for rel in SUITE_WORKLOAD_SPECS["classic"]:
                src_real = os.path.join(ROOT, *rel.split("/"))
                dst_copy = os.path.join(td, *rel.split("/"))
                os.makedirs(os.path.dirname(dst_copy), exist_ok=True)
                with open(src_real, "rb") as rf, open(dst_copy, "wb") as wf:
                    wf.write(rf.read())
                real_hashes[rel] = sha256_file(dst_copy)
            c_copy = os.path.join(res, "classic.linux-x86_64.json")
            real_classic["workload_hashes"] = real_hashes
            _write_json(c_copy, real_classic)
            ferrs, hist = check_freshness(res, td)
            assert not ferrs and not hist, (ferrs, hist)
            nbody_copy = os.path.join(td, "benchmarks", "c", "nbody.c")
            with open(nbody_copy, "a", encoding="utf-8") as f:
                f.write("/* drift */\n")
            ferrs, _ = check_freshness(res, td)
            assert len(ferrs) == 1 and "classic.linux-x86_64.json" in ferrs[0] and "benchmarks/c/nbody.c" in ferrs[0], ferrs
            cases += 1

        # 10. Directory completeness: every implementation file under benchmarks/v2/
        #     (MoonBit src plus C/Go/Pion/Rust/Zig) is covered by _V2_WORKLOAD_SPECS,
        #     and every cli_rosetta reference program file is covered by cli_rosetta.
        skip_dirs = {"_build", "target", ".zig-cache", "zig-out"}

        def _collect_files(rel_dir, pred):
            base = os.path.join(ROOT, *rel_dir.split("/"))
            found = set()
            for dirpath, dirnames, filenames in os.walk(base):
                dirnames[:] = sorted(d for d in dirnames if d not in skip_dirs)
                for fn in filenames:
                    if pred(fn):
                        full = os.path.join(dirpath, fn)
                        found.add(os.path.relpath(full, ROOT).replace(os.sep, "/"))
            return found

        v2_spec_set = set(_V2_WORKLOAD_SPECS)
        v2_moon_files = _collect_files(
            "benchmarks/v2/moonbit/src",
            lambda fn: fn == "moon.pkg" or fn.endswith((".mbt", ".c", ".h")),
        )
        assert v2_moon_files, "no files found under benchmarks/v2/moonbit/src"
        missing_v2_moon = sorted(v2_moon_files - v2_spec_set)
        assert not missing_v2_moon, f"_V2_WORKLOAD_SPECS missing MoonBit file(s): {missing_v2_moon}"
        for lang, exts in (
            ("c", (".c", ".h")),
            ("go", (".go",)),
            ("pion", (".pion",)),
            ("rust", (".rs",)),
            ("zig", (".zig",)),
        ):
            lang_files = _collect_files(f"benchmarks/v2/{lang}", lambda fn, ex=exts: fn.endswith(ex))
            assert lang_files, f"no files found under benchmarks/v2/{lang}"
            missing_lang = sorted(lang_files - v2_spec_set)
            assert not missing_lang, f"_V2_WORKLOAD_SPECS missing {lang} file(s): {missing_lang}"
        cli_spec_set = set(SUITE_WORKLOAD_SPECS["cli_rosetta"])
        cli_ref_files = _collect_files(
            "benchmarks/cli_rosetta/ref",
            lambda fn: fn.endswith((".c", ".h", ".go", ".mod", ".sum", ".pion", ".toml", ".lock", ".rs", ".zig")),
        )
        assert cli_ref_files, "no files found under benchmarks/cli_rosetta/ref"
        missing_cli_ref = sorted(cli_ref_files - cli_spec_set)
        assert not missing_cli_ref, f"SUITE_WORKLOAD_SPECS['cli_rosetta'] missing ref file(s): {missing_cli_ref}"
        cases += 1

        # 11. Adversarial check against real benchmarks/results/v2-sizes.darwin-arm64.json:
        #     strip historical, bind real _V2_WORKLOAD_SPECS hashes, mutate copied
        #     MoonBit main.mbt and host.c -> each must fail check_freshness().
        with tempfile.TemporaryDirectory() as td:
            res = os.path.join(td, "benchmarks", "results")
            os.makedirs(res)
            with open(os.path.join(saved_results, "v2-sizes.darwin-arm64.json"), encoding="utf-8") as f:
                real_v2 = json.load(f)
            real_v2.pop("historical", None)
            real_v2.pop("stale_reason", None)
            real_v2.pop("workload_hashes", None)
            real_v2_hashes = {}
            for rel in _V2_WORKLOAD_SPECS:
                src_real = os.path.join(ROOT, *rel.split("/"))
                dst_copy = os.path.join(td, *rel.split("/"))
                os.makedirs(os.path.dirname(dst_copy), exist_ok=True)
                with open(src_real, "rb") as rf, open(dst_copy, "wb") as wf:
                    wf.write(rf.read())
                real_v2_hashes[rel] = sha256_file(dst_copy)
            v2_copy = os.path.join(res, "v2-sizes.darwin-arm64.json")
            real_v2["workload_hashes"] = real_v2_hashes
            _write_json(v2_copy, real_v2)
            ferrs, hist = check_freshness(res, td)
            assert not ferrs and not hist, (ferrs, hist)
            for drift_rel, drift_patch in (
                ("benchmarks/v2/moonbit/src/json_query/main.mbt", b"\n// drift\n"),
                ("benchmarks/v2/moonbit/src/json_query/host.c", b"\n/* drift */\n"),
            ):
                target = os.path.join(td, *drift_rel.split("/"))
                with open(target, "rb") as f:
                    orig = f.read()
                with open(target, "wb") as f:
                    f.write(orig + drift_patch)
                ferrs, _ = check_freshness(res, td)
                assert (
                    len(ferrs) == 1
                    and "v2-sizes.darwin-arm64.json" in ferrs[0]
                    and drift_rel in ferrs[0]
                    and "historical" in ferrs[0]
                ), ferrs
                with open(target, "wb") as f:
                    f.write(orig)
                ferrs, hist = check_freshness(res, td)
                assert not ferrs and not hist, (ferrs, hist)
            cases += 1
    finally:
        RESULTS = saved_results
    if not quiet:
        print(f"[PASS] bench-tables self-test ({cases} cases, {time.time() - t0:.3f}s)")
    return 0


def main(argv=None):
    args = list(sys.argv[1:] if argv is None else argv)
    if args == ["--self-test"]:
        return self_test(quiet=False)
    if args and args[0] == "--stamp-hashes":
        if len(args) < 2:
            sys.stderr.write(__doc__)
            return 2
        res_path = args[1]
        rest = args[2:]
        suite = None
        if len(rest) >= 2 and rest[0] == "--suite":
            suite = rest[1]
            rest = rest[2:]
        elif rest and rest[0].startswith("--suite="):
            suite = rest[0].split("=", 1)[1]
            rest = rest[1:]
        if suite is not None and rest:
            sys.stderr.write("bench-tables: --suite cannot be combined with explicit workload paths\n")
            return 2
        try:
            return stamp_hashes(res_path, rest or None, root_dir=ROOT, suite=suite)
        except (OSError, ValueError) as e:
            sys.stderr.write(f"bench-tables: {e}\n")
            return 1
    if args == ["--check-freshness"]:
        errs = check_checksums()
        ferrs, hist = check_freshness()
        all_errs = errs + ferrs
        if all_errs:
            for e in all_errs:
                sys.stderr.write(e + "\n")
            return 1
        extra = f" ({len(hist)} historical)" if hist else ""
        print(f"bench-tables: checksums and workload freshness ok{extra}")
        return 0
    if len(args) != 1 or args[0] not in ("--check", "--write"):
        sys.stderr.write(__doc__)
        return 2
    write = args[0] == "--write"
    if not write:
        self_test(quiet=True)
    all_errs = check_checksums()
    ferrs, historical = check_freshness()
    all_errs += ferrs
    if all_errs:
        for e in all_errs:
            sys.stderr.write(e + "\n")
        return 1
    classic = load("classic.linux-x86_64.json")
    http = load("http-service.linux-x86_64.json")
    stale = []
    seen = set()
    for rel in FILES:
        path = os.path.join(ROOT, rel)
        with open(path, encoding="utf-8") as f:
            text = f.read()

        def sub(m):
            name = m.group(2)
            if name not in RENDER:
                raise SystemExit(f"{rel}: unknown bench-table `{name}`")
            seen.add(name)
            return m.group(1) + render_block(name, classic, http, historical) + "\n" + m.group(4)

        new = BLOCK.sub(sub, text)
        if new != text:
            stale.append(rel)
            if write:
                with open(path, "w", encoding="utf-8") as f:
                    f.write(new)
    missing = sorted(set(RENDER) - seen)
    if missing:
        sys.stderr.write("bench-tables: no marker found for: " + ", ".join(missing) + "\n")
        return 1
    if stale and not write:
        sys.stderr.write(
            "bench-tables: tables differ from benchmarks/results/*.json in: "
            + ", ".join(stale)
            + "\nrun: python3 scripts/bench-tables.py --write\n"
        )
        return 1
    print("bench-tables: " + ("rewrote " + ", ".join(stale) if stale else "tables match benchmarks/results"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
