"""E2E for `pionc docs` (SPEC.md §5.11): index freshness, every lookup mode, error
exits, and `pionc doc` (the user-package API command) left untouched."""
import json
import os
import runpy
from pathlib import Path
import subprocess
import sys
import tempfile

# Output is UTF-8 whatever the locale says (a Windows console or pipe
# defaults to cp1252, and a caller decodes this output as UTF-8).
sys.stdout.reconfigure(encoding="utf-8")
sys.stderr.reconfigure(encoding="utf-8")

pionc = str(Path(sys.argv[1]).resolve())
root = Path(__file__).resolve().parents[3]
failures = []


def run(*args, cwd=None):
    p = subprocess.run([pionc, *args], cwd=cwd, capture_output=True, text=True, encoding="utf-8")
    return p.returncode, p.stdout, p.stderr


def check(name, cond, detail=""):
    if cond:
        print(f"[PASS] {name}")
    else:
        print(f"[FAIL] {name}: {detail}")
        failures.append(name)


def docs_json(*args):
    rc, out, err = run("docs", *args, "--json")
    try:
        return rc, json.loads(out)
    except ValueError:
        return rc, {"_raw": out, "_err": err}


# 1. The generated module is in sync with its sources and within the size cap.
g = subprocess.run([sys.executable, str(root / "scripts" / "gen-docs-index.py"), "--check"],
                   capture_output=True, text=True, encoding="utf-8")
check("gen-docs-index --check", g.returncode == 0, g.stdout + g.stderr)
print(g.stdout.strip())

# 1b. The generator rejects drift. Each case changes one file of a scratch copy of
# the generator's inputs, runs the generator and puts the file back. A few
# copies let the cases run side by side (each run reads every compiler source;
# one after another they cost about 6 s on macOS and more on Windows). Only
# what the generator reads is copied: of std, each package's pion.toml and
# top-level non-test .pion files.
import concurrent.futures
import queue
import shutil

_gen_tmps = []
_gen_roots = queue.Queue()


def gen_copy():
    t = tempfile.TemporaryDirectory()
    g = Path(t.name)
    for sub in ("scripts", "docs", "compiler/src/core", "compiler/src/cli"):
        shutil.copytree(root / sub, g / sub, ignore=shutil.ignore_patterns("*_test.pion"))
    for pkg in sorted((root / "std").iterdir()):
        if (pkg / "pion.toml").is_file():
            (g / "std" / pkg.name).mkdir(parents=True)
            for f in pkg.iterdir():
                if f.name == "pion.toml" or (f.suffix == ".pion" and not f.name.endswith("_test.pion")):
                    shutil.copy(f, g / "std" / pkg.name / f.name)
    shutil.copy(root / "SPEC.md", g / "SPEC.md")
    shutil.copy(root / "README.md", g / "README.md")
    return t


for _ in range(min(4, os.cpu_count() or 1)):
    _gen_tmps.append(gen_copy())
    _gen_roots.put(Path(_gen_tmps[-1].name))


def gen_run(rel, mutate):
    g = _gen_roots.get()
    try:
        f = g / rel
        # Put back the exact bytes: text mode turns "\n" into "\r\n" on
        # Windows, and the copy is shared with later cases.
        orig = f.read_bytes()
        text = f.read_text(encoding="utf-8")
        changed = mutate(text)
        if changed != text:
            f.write_text(changed, encoding="utf-8")
        try:
            return subprocess.run([sys.executable, str(g / "scripts" / "gen-docs-index.py"), "--check"],
                                  capture_output=True, text=True, encoding="utf-8")
        finally:
            f.write_bytes(orig)
    finally:
        _gen_roots.put(g)


gen_cases = []


def gen_case(name, rel, mutate, why="FAIL"):
    gen_cases.append((name, rel, mutate, why))


gen_case("a stale module", "compiler/src/cli/docs_index.pion", lambda t: t.replace("@E fn ", "@E fnx ", 1))
gen_case("an unknown SPEC section", "docs/pionc-docs.md", lambda t: t.replace("| §3.2 | Functions", "| §99.9 | Functions", 1))
gen_case("a fabricated builtin method", "docs/pionc-docs.md", lambda t: t.replace("`pop() -> Option[T]`", "`Array::frobnicate()`", 1))
gen_case("an undocumented diagnostic code", "compiler/src/core/lint.pion", lambda t: t + '\nfn docs_drift_probe() -> String {\n  "E_DOCS_DRIFT_PROBE"\n}\n')
gen_case("an empty bullet line", "docs/pionc-docs.md", lambda t: t.replace("`pub` exports (`alias::f`).\n", "`pub` exports (`alias::f`).\n- \n", 1))
gen_case("a missing method list", "compiler/src/core/types.pion", lambda t: t.replace("fn check_method_call(", "fn check_method_call_renamed(", 1))
gen_case("a renamed std export", "std/fs/whole.pion", lambda t: t.replace("pub fn read_file(", "pub fn read_file_renamed(", 1))
gen_case("a std package missing from SPEC §7", "SPEC.md", lambda t: t.replace("- **`std/rand`**:", "- **`std-rand`**:", 1))
gen_case("a wrong World builtin return type", "docs/pionc-docs.md", lambda t: t.replace("fs_chmod(world, path : String, mode : Int) -> Bool", "fs_chmod(world, path : String, mode : Int) -> Int", 1))
gen_case("a World builtin without a signature", "docs/pionc-docs.md", lambda t: t.replace("\nclock_now_ms(world) -> Int64 | Wall-clock ms since the Unix epoch.", "", 1))
gen_case("a README std summary that drifted", "README.md", lambda t: t.replace("  - `std/dial`: ", "  - `std/dial`: Outdated ", 1), "README.md: the `std/<pkg>` list differs")
gen_case("a std package missing from the README", "README.md", lambda t: t.replace("  - `std/rand`: The operating system's CSPRNG.\n", "", 1), "README.md: the `std/<pkg>` list differs")
gen_case("hand-written topics over their 45,000 B cap", "docs/pionc-docs.md", lambda t: t.replace("### ffi | extern,c,ptr | §4.2 | C FFI\n", "### ffi | extern,c,ptr | §4.2 | C FFI\n" + ("Padding prose. " * 600) + "\n", 1), "without the std topic is")
gen_case("a std topic over its 12,000 B cap", "std/json/json.pion", lambda t: t + "".join("\npub fn docs_cap_probe_%04d() -> Int {\n  0\n}\n" % i for i in range(400)), "generated std topic is")
gen_case("a curated std entry", "docs/pionc-docs.md", lambda t: t + "\n### fs | - | §7 | Filesystem\nx\n")


def wrap_std_items(t):
    """SPEC.md with one sentence per line: continuation lines indented to the item text."""
    out = []
    for line in t.split("\n"):
        if line.startswith("- **`std/") and ". " in line:
            parts = line.split(". ")
            out.append(parts[0] + ".")
            out.extend("  " + p + ("." if i < len(parts) - 2 else "") for i, p in enumerate(parts[1:]))
        else:
            out.append(line)
    return "\n".join(out)


with concurrent.futures.ThreadPoolExecutor(max_workers=_gen_roots.qsize()) as ex:
    unchanged = ex.submit(gen_run, "SPEC.md", lambda t: t)
    wrapped = ex.submit(gen_run, "SPEC.md", wrap_std_items)
    rejected = [(c, ex.submit(gen_run, c[1], c[2])) for c in gen_cases]
    r = unchanged.result()
    check("gen-docs-index: the scratch copy of its inputs passes unchanged", r.returncode == 0, r.stdout + r.stderr)
    for (name, _, _, why), fut in rejected:
        r = fut.result()
        check(f"gen-docs-index rejects {name}", r.returncode == 1 and "FAIL" in r.stderr and why in r.stderr, r.stdout + r.stderr)
    r = wrapped.result()
    check("gen-docs-index: std summaries survive one-sentence-per-line SPEC.md", r.returncode == 0, r.stdout + r.stderr)
for t in _gen_tmps:
    t.cleanup()

# 1c. Every exported name of every std package has a signature: the export
# lists come from `pionc docs std --json`, so a new export is covered without
# touching this test (constants, types, functions, methods' types alike).
import concurrent.futures

rc, j = docs_json("std")
exports = []
for e in j.get("entries", []):
    body = e.get("body", "")
    if body.startswith("exports: "):
        exports.extend(e["key"] + "::" + n for n in body[len("exports: "):].split())


def lookup(q):
    rc, jj = docs_json(q)
    bodies = [x.get("body", "") for x in jj.get("entries", [])]
    ok = rc == 0 and jj.get("ok") is True and bodies and all("not found in" not in b for b in bodies) and any(q.split("::")[1] in b for b in bodies)
    return q, ok, bodies[:1]


# The full sweep checks the index's content, the same on every platform, and
# costs one pionc process per export: on Windows (slow process creation, a
# tight CI budget) one export per package is looked up instead, which still
# covers reading signatures from the toolchain's own directory there.
full = os.name != "nt"
if not full:
    seen, sample = set(), []
    for q in exports:
        pkg = q.split("::")[0]
        if pkg not in seen:
            seen.add(pkg)
            sample.append(q)
    exports_run = sample
else:
    exports_run = exports
with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
    results = list(ex.map(lookup, exports_run))
missing = [q for q, ok, _ in results if not ok]
if full:
    check(f"docs <pkg>::<name> finds a signature for all {len(exports)} std exports", len(exports) > 400 and not missing,
          f"{len(missing)} not found: " + " ".join(missing[:40]))
else:
    print(f"SKIPPED: docs lookup of all {len(exports)} std exports (Windows: one per package instead, the full sweep runs on Linux and macOS)")
    check(f"docs <pkg>::<name> finds a signature for one export of each of {len(exports_run)} std packages", len(exports) > 400 and not missing,
          f"{len(missing)} not found: " + " ".join(missing[:40]))

# 2. Listing.
rc, j = docs_json()
names = [t["name"] for t in j.get("topics", [])]
check("docs --json lists topics", rc == 0 and j.get("ok") is True and j.get("mode") == "list"
      and names == ["syntax", "types", "verify", "builtins", "errors", "cli", "world", "std"], j)
check("docs --json index size (hand-written 45,000 + std topic 12,000 at most)", 20_000 <= j.get("bytes", 0) <= 57_000, j.get("bytes"))
print(f"index: {j.get('entries')} entries, {j.get('bytes')} bytes")
rc, out, _ = run("docs")
check("docs text listing", rc == 0 and "topics:" in out and "verify" in out, out)


def keys(j):
    return [e["topic"] + "/" + e["key"] for e in j.get("entries", [])]


# 3. Topics.
rc, j = docs_json("verify")
check("docs verify", rc == 0 and j["ok"] and j["mode"] == "topic" and "verify/#verify" in keys(j)
      and any("Float" in e["body"] for e in j["entries"]), j)
rc, j = docs_json("builtins")
bodies = "\n".join(e["body"] for e in j.get("entries", []))
check("docs builtins", rc == 0 and j["ok"] and "builtins/Array" in keys(j)
      and "methods(Array):" in bodies and " push " in bodies and "methods(Map):" in bodies, keys(j))
rc, j = docs_json("errors", "verify")
check("docs errors <heading>", rc == 0 and j["ok"] and j["count"] >= 7
      and all(e["key"].startswith("E_VERIFY") or "verify" in (e["title"] + e["key"]).lower() for e in j["entries"]), keys(j))

# 4. Symbols.
rc, j = docs_json("E_PROFILE_STRIPPED")
check("docs E_PROFILE_STRIPPED", rc == 0 and j["ok"] and keys(j) == ["errors/E_PROFILE_STRIPPED"]
      and "strip" in j["entries"][0]["title"], j)
rc, j = docs_json("Bytes::write_u32_be")
check("docs Bytes::write_u32_be", rc == 0 and keys(j) == ["builtins/Bytes"]
      and "write_u32_be" in j["entries"][0]["body"], j)
rc, j = docs_json("Array::push")
check("docs Array::push", rc == 0 and j["ok"] and keys(j) == ["builtins/Array"], j)
rc, j = docs_json("Int64::to_double")
check("docs Int64::to_double (alias type)", rc == 0 and keys(j) == ["builtins/Int"], j)
rc, j = docs_json("#verify")
check("docs #verify", rc == 0 and keys(j) == ["verify/#verify"], j)
rc, j = docs_json("World")
check("docs World", rc == 0 and keys(j) == ["world/World"] and "fs_read" in j["entries"][0]["body"], j)
gen = runpy.run_path(str(root / "scripts/gen-docs-index.py"))
builtins = gen["world_builtin_sigs"](gen["read"](gen["TYPES"]))
summary = [x.partition(": ")[2].split() for x in j["entries"][0]["body"].splitlines() if x.startswith("World-gated builtins ")]
check("World summary lists every builtin once", [sorted(x) for x in summary] == [sorted(builtins)], j)
for sym in ("clock_monotonic_us", "fs_mmap_ro", "fs_write_atomic_bytes"):
    rc, j = docs_json(sym)
    check(f"docs {sym}", rc == 0 and keys(j) == ["world/os-primitives"] and sym in j["entries"][0]["body"], j)
rc, j = docs_json("e_not_send")
check("docs case-insensitive symbol", rc == 0 and keys(j) == ["errors/E_NOT_SEND"], j)
rc, out, _ = run("docs", "Array::push")
check("docs Array::push text", rc == 0 and "== builtins/Array" in out and "methods(Array):" in out, out)

# 4b. std packages and World builtin signatures.
rc, j = docs_json("fs::read_file")
check("docs fs::read_file (signature from std/)", rc == 0 and keys(j) == ["std/fs::read_file"]
      and "fn read_file(w: World, path: String) -> Result[Bytes, ioerr::IoError]" in j["entries"][0]["body"], j)
rc, j = docs_json("read_file")
check("docs read_file (bare std export)", rc == 0 and keys(j) == ["std/fs::read_file"], j)
rc, j = docs_json("IoError")
check("docs IoError (a std type)", rc == 0 and keys(j) == ["std/ioerr::IoError"]
      and "struct IoError" in j["entries"][0]["body"], j)
rc, j = docs_json("std")
check("docs std (topic lists every package)", rc == 0 and j.get("mode") == "topic"
      and {"std/fs", "std/proc", "std/fetch", "std/os", "std/ioerr"} <= set(keys(j)), keys(j))
rc, j = docs_json("--topic", "std", "fs")
check("docs --topic std fs (package entry)", rc == 0 and keys(j) == ["std/fs"]
      and j["entries"][0]["body"].startswith("exports: ") and " read_file " in j["entries"][0]["body"], j)
rc, j = docs_json("fs::no_such_name")
check("docs fs::no_such_name is a miss", rc == 1 and j.get("code") == "E_DOCS_NOT_FOUND", j)
rc, j = docs_json("--topic", "cli", "read_file")
check("docs --topic cli read_file stays in cli", rc == 1 and j.get("code") == "E_DOCS_NOT_FOUND", j)
rc, j = docs_json("fs_chmod")
check("docs fs_chmod (World builtin signature)", rc == 0 and keys(j) == ["world/fs_chmod"]
      and j["entries"][0]["title"] == "fs_chmod(world, path : String, mode : Int) -> Bool", j)
rc, j = docs_json("search", "atomic")
check("docs search atomic reaches std/fs", rc == 0 and "std/fs" in keys(j), keys(j))
with tempfile.TemporaryDirectory() as d:
    lone = Path(d) / ("pionc.exe" if os.name == "nt" else "pionc")
    shutil.copy(pionc, lone)
    env = {k: v for k, v in os.environ.items() if k != "PION_SRC"}
    p = subprocess.run([str(lone), "docs", "fs::read_file", "--json"], capture_output=True, text=True, encoding="utf-8", env=env, cwd=d)
    try:
        jl = json.loads(p.stdout)
    except ValueError:
        jl = {}
    check("docs fs::read_file without a std directory", p.returncode == 0 and jl.get("ok") is True
          and jl["entries"][0]["body"].startswith("signatures: unavailable"), p.stdout + p.stderr)

# 5. Search.
rc, j = docs_json("search", "verify", "float")
check("docs search verify float", rc == 0 and j["ok"] and j["mode"] == "search" and j["count"] >= 1
      and all("verify" in (e["topic"] + e["key"] + e["title"] + e["body"]).lower()
              and "float" in (e["topic"] + e["key"] + e["title"] + e["body"]).lower() for e in j["entries"]), j)
rc, j = docs_json("--topic", "verify", "--search", "closure")
check("docs --topic verify --search closure", rc == 0 and j["ok"] and j["count"] >= 1
      and all(e["topic"] == "verify" for e in j["entries"]), j)
rc, j = docs_json("search", "e")
check("docs search default limit 30", rc == 0 and j["count"] == 30 and j["total"] > 30 and j["truncated"] is True, j.get("count"))
rc, j = docs_json("search", "e", "--limit", "3")
check("docs search --limit 3", rc == 0 and j["count"] == 3 and j["truncated"] is True, j.get("count"))

# 6. Failures: exit 1 and ok:false.
rc, j = docs_json("NoSuchThing_xyz")
check("docs unknown symbol", rc == 1 and j.get("ok") is False and j.get("code") == "E_DOCS_NOT_FOUND"
      and "topics" in j, j)
rc, j = docs_json("Array::no_such_method")
check("docs unknown method", rc == 1 and j.get("ok") is False, j)
rc, j = docs_json("search", "zzqqxx")
check("docs search miss", rc == 1 and j.get("ok") is False and j.get("code") == "E_DOCS_NOT_FOUND", j)
rc, j = docs_json("--topic", "nosuch", "x")
check("docs unknown --topic", rc == 1 and j.get("ok") is False and j.get("code") == "E_INVALID_ARGS", j)
for bad in ("0", "-2", "x"):
    rc, j = docs_json("search", "verify", "--limit", bad)
    check(f"docs --limit {bad}", rc == 1 and j.get("ok") is False and j.get("code") == "E_INVALID_ARGS", j)
rc, j = docs_json("--bogus")
check("docs unknown option", rc == 1 and j.get("ok") is False and j.get("code") == "E_INVALID_ARGS", j)
rc, out, err = run("docs", "NoSuchThing_xyz")
check("docs miss text", rc == 1 and "error[E_DOCS_NOT_FOUND]" in err, err)

# 6a. A miss names the nearest entries, and a suggestion is looked up as it is printed.
for q, want in ((["search", "string", "trim", "split", "lower"], "builtins/String"),
                (["search", "closure", "capture", "variable"], "syntax/closures"),
                (["search", "struct", "literal"], "types/struct"),
                (["Array::map"], "builtins/Array")):
    rc, j = docs_json(*q)
    sugg = j.get("suggestions") or [""]
    check(f"docs {' '.join(q)}: suggests {want} first", rc == 1 and sugg[0] == want, j)
    rc, j = docs_json(sugg[0])
    check(f"docs {sugg[0]}", rc == 0 and keys(j) == [want], j)
rc, j = docs_json("search", "zzqqxx", "yyqqzz")
check("docs search miss with nothing near", rc == 1 and j.get("suggestions") == [], j)
rc, j = docs_json("jsx")
check("docs jsx", rc == 0 and keys(j) == ["syntax/tags"], j)

# 6b. Review round 2 regressions: blank words, --topic "", Type::method parsing, search forms.
rc, j = docs_json("  World")
check("docs '  World' (leading spaces)", rc == 0 and keys(j) == ["world/World"], j)
rc, j = docs_json("  verify  ")
check("docs '  verify  ' (topic with spaces)", rc == 0 and j.get("mode") == "topic" and "verify/#verify" in keys(j), j)
rc, j = docs_json("   ")
check("docs '   ' (blank query: miss, no suggestions)", rc == 1 and j.get("ok") is False
      and j.get("code") == "E_DOCS_NOT_FOUND" and j.get("suggestions") == [], j)
rc, j = docs_json("--topic", "")
check("docs --topic '' rejected", rc == 1 and j.get("code") == "E_INVALID_ARGS", j)
rc, j = docs_json("Array::methods(Array):")
check("docs Array::methods(Array): is a miss", rc == 1 and j.get("ok") is False, j)
rc, j = docs_json("array::push")
check("docs array::push (case-insensitive)", rc == 0 and keys(j) == ["builtins/Array"], j)
rc, j = docs_json("search", "verify", "--search", "float")
check("docs search verify --search float", rc == 0 and j.get("mode") == "search" and j.get("query") == "verify float"
      and j["count"] >= 1, j)
rc, j = docs_json("--topic", "cli", "search")
check("docs --topic cli search -> cli/search", rc == 0 and j.get("mode") == "symbol" and keys(j) == ["cli/search"], j)
rc, j = docs_json("fn")
fn_body = next((e["body"] for e in j.get("entries", []) if e["key"] == "fn"), "")
check("syntax/fn body has no dangling bullet", rc == 0 and fn_body and not fn_body.rstrip().endswith("-")
      and all(l.strip() not in ("-", "*") for l in fn_body.split("\n")), fn_body)

# 7. `pionc doc` (user-package API) is unchanged.
with tempfile.TemporaryDirectory() as d:
    os.makedirs(os.path.join(d, "src"))
    with open(os.path.join(d, "pion.toml"), "w", encoding="utf-8") as f:
        f.write('[package]\nname = "docpkg"\nversion = "0.1.0"\n')
    with open(os.path.join(d, "src", "lib.pion"), "w", encoding="utf-8") as f:
        f.write("pub struct P {\n  x : Int\n}\n\n///|\npub fn add(a : Int, b : Int) -> Int {\n  a + b\n}\n\n///|\nfn hidden() -> Int {\n  1\n}\n")
    rc, out, err = run("doc", "--json", ".", cwd=d)
    try:
        j = json.loads(out)
    except ValueError:
        j = {}
    pk = j.get("packages", [{}])[0]
    items = [(i.get("kind"), i.get("name")) for i in pk.get("items", [])]
    check("pionc doc --json unchanged", rc == 0 and pk.get("name") == "docpkg"
          and items == [("struct", "P"), ("fn", "add")]
          and all(set(i) == {"kind", "name", "sig", "file", "line"} for i in pk["items"]), out + err)

if failures:
    print(f"[SUMMARY] pionc docs e2e: {len(failures)} failed: {', '.join(failures)}")
    sys.exit(1)
print("[SUMMARY] pionc docs e2e: all passed")
