#!/usr/bin/env python3
"""Renders the benchmark tables of README.md and benchmarks/README.md from benchmarks/results/*.json.

    python3 scripts/bench-tables.py --write   # after replacing a results file with a new run
    python3 scripts/bench-tables.py --check   # exit 1 if a table differs from the results (CI)

A table lives between `<!-- bench-table:NAME -->` and `<!-- /bench-table -->`; everything between
the two markers is generated, so a number in a table cannot drift from the results file. The prose
around the tables is written by hand: reread it whenever --write changes a table.
Python 3 standard library only.
"""
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RESULTS = os.path.join(ROOT, "benchmarks", "results")
FILES = ["README.md", os.path.join("benchmarks", "README.md")]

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


def main():
    if len(sys.argv) != 2 or sys.argv[1] not in ("--check", "--write"):
        sys.stderr.write(__doc__)
        return 2
    write = sys.argv[1] == "--write"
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
            return m.group(1) + RENDER[name](classic, http) + "\n" + m.group(4)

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
