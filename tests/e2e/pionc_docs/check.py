"""E2E for `pionc docs` (SPEC.md §5.11): index freshness, every lookup mode, error
exits, and `pionc doc` (the user-package API command) left untouched."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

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
                   capture_output=True, text=True)
check("gen-docs-index --check", g.returncode == 0, g.stdout + g.stderr)
print(g.stdout.strip())

# 1b. The generator rejects drift (run on a scratch copy of its inputs).
import shutil


def gen_case(name, rel, mutate):
    with tempfile.TemporaryDirectory() as d:
        for sub in ("scripts", "docs", "compiler/src/core", "compiler/src/cli"):
            shutil.copytree(root / sub, Path(d) / sub, ignore=shutil.ignore_patterns("*_test.pion"))
        shutil.copy(root / "SPEC.md", Path(d) / "SPEC.md")
        f = Path(d) / rel
        f.write_text(mutate(f.read_text(encoding="utf-8")), encoding="utf-8")
        r = subprocess.run([sys.executable, str(Path(d) / "scripts" / "gen-docs-index.py"), "--check"],
                           capture_output=True, text=True)
        check(f"gen-docs-index rejects {name}", r.returncode == 1 and "FAIL" in r.stderr, r.stdout + r.stderr)


gen_case("a stale module", "compiler/src/cli/docs_index.pion", lambda t: t.replace("@E fn ", "@E fnx ", 1))
gen_case("an unknown SPEC section", "docs/pionc-docs.md", lambda t: t.replace("| §3.2 | Functions", "| §99.9 | Functions", 1))
gen_case("a fabricated builtin method", "docs/pionc-docs.md", lambda t: t.replace("`pop() -> Option[T]`", "`Array::frobnicate()`", 1))
gen_case("an undocumented diagnostic code", "compiler/src/core/lint.pion", lambda t: t + '\nfn docs_drift_probe() -> String {\n  "E_DOCS_DRIFT_PROBE"\n}\n')
gen_case("an empty bullet line", "docs/pionc-docs.md", lambda t: t.replace("`pub` exports (`alias::f`).\n", "`pub` exports (`alias::f`).\n- \n", 1))
gen_case("a missing method list", "compiler/src/core/types.pion", lambda t: t.replace("fn check_method_call(", "fn check_method_call_renamed(", 1))

# 2. Listing.
rc, j = docs_json()
names = [t["name"] for t in j.get("topics", [])]
check("docs --json lists topics", rc == 0 and j.get("ok") is True and j.get("mode") == "list"
      and names == ["syntax", "types", "verify", "builtins", "errors", "cli", "world"], j)
check("docs --json index size", 20_000 <= j.get("bytes", 0) <= 45_000, j.get("bytes"))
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
rc, j = docs_json("Array::push")
check("docs Array::push", rc == 0 and j["ok"] and keys(j) == ["builtins/Array"], j)
rc, j = docs_json("Int64::to_double")
check("docs Int64::to_double (alias type)", rc == 0 and keys(j) == ["builtins/Int"], j)
rc, j = docs_json("#verify")
check("docs #verify", rc == 0 and keys(j) == ["verify/#verify"], j)
rc, j = docs_json("World")
check("docs World", rc == 0 and keys(j) == ["world/World"] and "fs_read" in j["entries"][0]["body"], j)
for sym in ("clock_monotonic_us", "fs_mmap_ro", "fs_write_atomic_bytes"):
    rc, j = docs_json(sym)
    check(f"docs {sym}", rc == 0 and keys(j) == ["world/os-primitives"] and sym in j["entries"][0]["body"], j)
rc, j = docs_json("e_not_send")
check("docs case-insensitive symbol", rc == 0 and keys(j) == ["errors/E_NOT_SEND"], j)
rc, out, _ = run("docs", "Array::push")
check("docs Array::push text", rc == 0 and "== builtins/Array" in out and "methods(Array):" in out, out)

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
    with open(os.path.join(d, "pion.toml"), "w") as f:
        f.write('[package]\nname = "docpkg"\nversion = "0.1.0"\n')
    with open(os.path.join(d, "src", "lib.pion"), "w") as f:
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
