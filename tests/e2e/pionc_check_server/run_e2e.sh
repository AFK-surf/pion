#!/bin/sh
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pionc_check_server_e2e.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "[e2e] pionc_check_server: protocol, equivalence, query types, 19-case for-in matrix, pipe regression"

# 1. Protocol, 4-way equivalence, reload, filter_files, 64 MiB limit, query types, byte-identical diagnostics
python3 -S - "$PIONC" "$TMP_DIR" <<'PY'
import hashlib
import json
import os
import subprocess
import sys

pionc = sys.argv[1]
tmp = sys.argv[2]

ws = os.path.join(tmp, "ws")
dep_dir = os.path.join(ws, "dep")
app_dir = os.path.join(ws, "app")
os.makedirs(os.path.join(dep_dir, "src"), exist_ok=True)
os.makedirs(os.path.join(app_dir, "src"), exist_ok=True)
os.makedirs(os.path.join(app_dir, "tests"), exist_ok=True)

with open(os.path.join(dep_dir, "pion.toml"), "w") as f:
    f.write('[package]\nname = "dep"\nversion = "0.1.0"\n')
with open(os.path.join(dep_dir, "src", "lib.pion"), "w") as f:
    f.write('pub struct Val { x : Int }\npub fn make(n : Int) -> Val { Val::{ x: n + 1 } }\n')

with open(os.path.join(app_dir, "pion.toml"), "w") as f:
    f.write('[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../dep" }\n')

src_a = 'import "dep" as d\nfn main() -> Int { d::make(41).x }\n'
src_b = 'import "dep" as d\nfn main() -> Int { let v : String = d::make(41).x\n 0 }\n'
test_src = 'test "t1" { debug_assert(main() == 42, "ok") }\n'

with open(os.path.join(app_dir, "src", "main.pion"), "w") as f:
    f.write(src_a)
with open(os.path.join(app_dir, "tests", "app_test.pion"), "w") as f:
    f.write(test_src)

# Use isolated CAS dir so cold vs hot stub is deterministic
env_cold = os.environ.copy()
env_cold["PION_CACHE_DIR"] = os.path.join(tmp, "cas_cold")

def run_check_json(env):
    p = subprocess.run([pionc, "check", "--json", app_dir], capture_output=True, text=True, env=env)
    return p.returncode, p.stdout.strip()

def start_server(env, extra=None):
    cmd = [pionc, "check", "--server"] + (extra or []) + [app_dir]
    return subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)

def rpc(proc, line):
    proc.stdin.write(line + "\n")
    proc.stdin.flush()
    out = proc.stdout.readline()
    assert out, f"server exited early, stderr={proc.stderr.read()}"
    return out.rstrip("\r\n")

# (a) Cold source vs hot stub vs fresh process vs 50-round A -> B -> A equivalence + byte-for-byte diagnostic parity
rc_cli_a, out_cli_a = run_check_json(env_cold)
assert rc_cli_a == 0, f"cli check A failed: {out_cli_a}"

# Cold server (fresh CAS)
env_srv_cold = os.environ.copy()
env_srv_cold["PION_CACHE_DIR"] = os.path.join(tmp, "cas_srv_cold")
s1 = start_server(env_srv_cold)
r_cold_a = json.loads(rpc(s1, json.dumps({"id": 9007199254740993123456789})))
assert r_cold_a["ok"] is True and r_cold_a["diagnostics"] == []
# Verify big-int id echoed verbatim!
raw_big = rpc(s1, '{"id":9007199254740993123456789,"include_types":false}')
assert '"id":9007199254740993123456789' in raw_big, f"big-int id not preserved: {raw_big}"

# Check byte-for-byte diagnostic parity on broken root (src_b)
r_b_srv = json.loads(rpc(s1, json.dumps({"files": {"src/main.pion": src_b}})))
assert r_b_srv["ok"] is False and len(r_b_srv["diagnostics"]) > 0
with open(os.path.join(app_dir, "src", "main.pion"), "w") as f:
    f.write(src_b)
rc_cli_b, out_cli_b = run_check_json(env_cold)
assert rc_cli_b == 1
assert json.dumps(r_b_srv["diagnostics"], separators=(",", ":")) == json.dumps(json.loads(out_cli_b)["diagnostics"], separators=(",", ":")), \
    f"diag mismatch:\nserver={r_b_srv['diagnostics']}\ncli={json.loads(out_cli_b)['diagnostics']}"
with open(os.path.join(app_dir, "src", "main.pion"), "w") as f:
    f.write(src_a)

# (a2) An edit whose place shows only in the text of the file: the server, which has that file parsed already, gives it as well
with_edits = {
    "a declared type": 'struct P { a : Array[ Int ] }\nfn f(p : P) -> String { p.a }\nfn g(p : P) -> String { p.a }\n',
    "a `?`": 'fn part(s : String) -> Result[Int, String] { if s == "" { Err("empty") } else { Ok(1) } }\n'
             'fn both(s : String) -> Result[Int, String] {\n  let n = part(s)\n  Ok(n + 1)\n}\n',
    "a method of two traits": 'trait A { fn get(self : Self) -> Int }\ntrait B { fn get(self : Self) -> Int }\n'
                              'impl A for Int { fn get(self : Int) -> Int { 1 } }\nimpl B for Int { fn get(self : Int) -> Int { 2 } }\n'
                              'fn f(n : Int) -> Int { n.get() }\n',
    "a function as a value": 'fn same[T](x : T) -> T { x }\nfn f[T](y : T) -> T {\n  let g = same\n  y\n}\n',
    "a lock": 'pub fn f(m : Mutex[Array[Int]]) -> Unit {\n  let v = m.lock()\n  v.push(1)\n  m.unlock()\n}\n',
}
for what, broken in with_edits.items():
    text = broken + "fn main() -> Int { 0 }\n"
    with open(os.path.join(app_dir, "src", "main.pion"), "w") as f:
        f.write(text)
    want = json.loads(run_check_json(env_cold)[1])["diagnostics"]
    assert any(d.get("edits") for d in want), f"{what}: no edit in {want}"
    for more in ({}, {"include_types": True}):
        got = json.loads(rpc(s1, json.dumps({"files": {"src/main.pion": text}, **more})))["diagnostics"]
        assert got == want, f"{what}, {more}:\nserver={got}\ncli={want}"
    q = subprocess.run([pionc, "query", "types", "--json", app_dir], capture_output=True, text=True, env=env_cold)
    assert json.loads(q.stdout)["diagnostics"] == want, f"{what}: query types={q.stdout}\ncli={want}"
with open(os.path.join(app_dir, "src", "main.pion"), "w") as f:
    f.write(src_a)

# 50-round A -> B -> A stability (stateless overlay + no ImportedPkg mutation)
dig_a_ref = hashlib.sha256(rpc(s1, json.dumps({"files": {"src/main.pion": src_a}, "include_types": True})).encode()).hexdigest()
dig_b_ref = hashlib.sha256(rpc(s1, json.dumps({"files": {"src/main.pion": src_b}, "include_types": True})).encode()).hexdigest()
for r in range(50):
    da = hashlib.sha256(rpc(s1, json.dumps({"files": {"src/main.pion": src_a}, "include_types": True})).encode()).hexdigest()
    db = hashlib.sha256(rpc(s1, json.dumps({"files": {"src/main.pion": src_b}, "include_types": True})).encode()).hexdigest()
    assert da == dig_a_ref and db == dig_b_ref, f"round {r} diverged!"

# Hot stub server (reusing populated CAS)
s2 = start_server(env_srv_cold)
da_hot = hashlib.sha256(rpc(s2, json.dumps({"files": {"src/main.pion": src_a}, "include_types": True})).encode()).hexdigest()
assert da_hot == dig_a_ref, "hot stub server diverged from cold source server!"

# (b) 3-state filter_files + include_tests
r_f_all = json.loads(rpc(s2, json.dumps({"include_types": True, "include_tests": True})))
assert len(r_f_all["types"]) == 2, f"expected 2 files with include_tests, got {len(r_f_all['types'])}"
r_f_empty = json.loads(rpc(s2, json.dumps({"include_types": True, "filter_files": []})))
assert r_f_empty["types"] == [], f"expected empty types for filter_files:[], got {r_f_empty['types']}"
r_f_one = json.loads(rpc(s2, json.dumps({"include_types": True, "include_tests": True, "filter_files": ["src/main.pion"]})))
assert [f["file"] for f in r_f_one["types"]] == ["src/main.pion"]

# (c) Duplicate JSON key rejection, mixing quit/reload, path validation
r_dup = json.loads(rpc(s2, '{"id":1,"id":2}'))
assert "protocol_error" in r_dup
r_mix = json.loads(rpc(s2, '{"quit":true,"files":{}}'))
assert "protocol_error" in r_mix
r_badp = json.loads(rpc(s2, '{"files":{"../escape.pion":"fn f() {}"}}'))
assert "protocol_error" in r_badp
r_rem_miss = json.loads(rpc(s2, '{"removed":["src/does_not_exist.pion"]}'))
assert "protocol_error" in r_rem_miss
r_overlap = json.loads(rpc(s2, '{"files":{"src/main.pion":"fn main() -> Int { 0 }"},"removed":["src/main.pion"]}'))
assert "protocol_error" in r_overlap

# (c2) Priority `id` extraction on invalid fields + verbatim raw string `id` (`\u0061`) + case-insensitive filter_files collision
r_id_err1 = rpc(s2, '{"quit":1,"id":5}')
j_id_err1 = json.loads(r_id_err1)
assert j_id_err1["ok"] is False and j_id_err1["id"] == 5 and "protocol_error" in j_id_err1
r_id_err2 = rpc(s2, '{"include_types":"x","id":"\\u0061"}')
assert '"id":"\\u0061"' in r_id_err2 and json.loads(r_id_err2)["ok"] is False
r_ci_filter = json.loads(rpc(s2, '{"id":"ci1","include_types":true,"filter_files":["src/main.pion","src/MAIN.pion"]}'))
assert r_ci_filter["ok"] is False and r_ci_filter["id"] == "ci1" and "protocol_error" in r_ci_filter

# (c3) Nested duplicate-key error preserves unique top-level `id`; duplicate top-level `id` omits `id`
r_nested_dup = json.loads(rpc(s2, '{"id":42,"files":{"src/a.pion":"","src/a.pion":""}}'))
assert r_nested_dup["ok"] is False and r_nested_dup["id"] == 42 and "protocol_error" in r_nested_dup
r_top_dup_id = json.loads(rpc(s2, '{"id":1,"id":2}'))
assert r_top_dup_id["ok"] is False and "id" not in r_top_dup_id and "protocol_error" in r_top_dup_id

# (c4) Cross-set case-insensitive collisions for `filter_files` vs `files`, `removed`, and active files
r_ci_f_flt = json.loads(rpc(s2, '{"id":"ci2","files":{"src/a.pion":"fn a() -> Int { 1 }"},"filter_files":["src/A.pion"]}'))
assert r_ci_f_flt["ok"] is False and r_ci_f_flt["id"] == "ci2" and "protocol_error" in r_ci_f_flt
r_ci_r_flt = json.loads(rpc(s2, '{"id":"ci3","removed":["src/main.pion"],"filter_files":["src/MAIN.pion"]}'))
assert r_ci_r_flt["ok"] is False and r_ci_r_flt["id"] == "ci3" and "protocol_error" in r_ci_r_flt
r_ci_act_flt = json.loads(rpc(s2, '{"id":"ci4","filter_files":["src/MAIN.pion"]}'))
assert r_ci_act_flt["ok"] is False and r_ci_act_flt["id"] == "ci4" and "protocol_error" in r_ci_act_flt
# Exact spelling match between `files`/`active` and `filter_files` must succeed
r_ci_exact = json.loads(rpc(s2, '{"id":"ci5","include_types":true,"filter_files":["src/main.pion"]}'))
assert r_ci_exact["ok"] is True and r_ci_exact["id"] == "ci5" and len(r_ci_exact["types"]) == 1

# (d) Atomic reload: missing or broken pion.toml MUST NOT fall back to directory mode and MUST retain old snapshot
os.rename(os.path.join(app_dir, "pion.toml"), os.path.join(app_dir, "pion.toml.bak"))
r_rel_missing = json.loads(rpc(s2, '{"id":"r0","reload":true}'))
assert r_rel_missing["ok"] is False and r_rel_missing["id"] == "r0" and "protocol_error" in r_rel_missing
r_after_missing = json.loads(rpc(s2, '{"id":"r0_chk","include_types":true}'))
assert r_after_missing["ok"] is True and len(r_after_missing["types"]) == 1
os.rename(os.path.join(app_dir, "pion.toml.bak"), os.path.join(app_dir, "pion.toml"))

with open(os.path.join(app_dir, "pion.toml"), "w") as f:
    f.write("not valid toml [[[")
r_rel_fail = json.loads(rpc(s2, '{"id":"r1","reload":true}'))
assert r_rel_fail["ok"] is False and "protocol_error" in r_rel_fail
# Old snapshot must still work!
r_after_fail = json.loads(rpc(s2, '{"id":"r2"}'))
assert r_after_fail["ok"] is True

# Restore manifest & break upstream dep -> reload preserves upstream diags
with open(os.path.join(app_dir, "pion.toml"), "w") as f:
    f.write('[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../dep" }\n')
with open(os.path.join(dep_dir, "src", "lib.pion"), "w") as f:
    f.write('pub struct Val { x : Int }\npub fn make(n : Int) -> Val { Val::{ x: "bad" } }\n')
r_rel_bad_up = json.loads(rpc(s2, '{"id":"r3","reload":true}'))
assert r_rel_bad_up["reloaded"] is True and r_rel_bad_up["ok"] is False and len(r_rel_bad_up["diagnostics"]) > 0
# Checking root still includes upstream diags
r_chk_bad_up = json.loads(rpc(s2, '{"id":"r4"}'))
assert r_chk_bad_up["ok"] is False and len(r_chk_bad_up["diagnostics"]) > 0

# Fix upstream & reload
with open(os.path.join(dep_dir, "src", "lib.pion"), "w") as f:
    f.write('pub struct Val { x : Int }\npub fn make(n : Int) -> Val { Val::{ x: n + 1 } }\n')
r_rel_ok = json.loads(rpc(s2, '{"id":"r5","reload":true}'))
assert r_rel_ok["reloaded"] is True and r_rel_ok["ok"] is True

# (e) Quit & clean EOF + no-trailing-LF EOF
r_quit = json.loads(rpc(s2, '{"id":"q1","quit":true}'))
assert r_quit == {"id": "q1", "ok": True, "quit": True}
assert s2.wait(timeout=10) == 0

# Quit s1 via clean EOF after a line with no trailing LF
s1.stdin.write('{"id":"last_no_lf"}')
s1.stdin.close()
last_line = s1.stdout.readline().strip()
assert json.loads(last_line)["id"] == "last_no_lf" and json.loads(last_line)["ok"] is True
assert s1.wait(timeout=10) == 0

# (f) Exact 64 MiB frame & >64 MiB frame recovery followed by valid frame
s3 = start_server(env_srv_cold)
limit = 64 * 1024 * 1024
prefix = '{"id":"exact","files":{"src/main.pion":"fn main() -> Int { 0 } //'
suffix = '"}}'
pad_exact = "a" * (limit - len(prefix) - len(suffix))
exact_line = prefix + pad_exact + suffix
assert len(exact_line) == limit
r_exact = json.loads(rpc(s3, exact_line))
assert r_exact["id"] == "exact" and r_exact["ok"] is True

over_line = prefix + ("b" * (limit - len(prefix) - len(suffix) + 16)) + suffix
r_over = json.loads(rpc(s3, over_line))
assert r_over["ok"] is False and "64 MiB" in r_over["protocol_error"]
# Valid frame right after oversized frame must succeed cleanly!
r_recover = json.loads(rpc(s3, '{"id":"after_over"}'))
assert r_recover["id"] == "after_over" and r_recover["ok"] is True
s3.stdin.close()
assert s3.wait(timeout=10) == 0

# (g) `pionc query types --json` CLI
qt_p = subprocess.run([pionc, "query", "types", "--json", app_dir], capture_output=True, text=True, env=env_srv_cold)
assert qt_p.returncode == 0, f"query types failed: {qt_p.stderr}"
qt_j = json.loads(qt_p.stdout)
assert qt_j["ok"] is True and len(qt_j["files"]) == 1 and qt_j["files"][0]["file"] == "src/main.pion"

# (h) `reload` pins startup-selected workspace member package root directory
ws_dir = os.path.join(tmp, "ws_pin")
os.makedirs(os.path.join(ws_dir, "first", "src"), exist_ok=True)
os.makedirs(os.path.join(ws_dir, "second", "src"), exist_ok=True)
with open(os.path.join(ws_dir, "pion.toml"), "w") as f:
    f.write('[workspace]\nmembers = ["first"]\n')
with open(os.path.join(ws_dir, "first", "pion.toml"), "w") as f:
    f.write('[package]\nname = "app"\nversion = "0.1.0"\n')
with open(os.path.join(ws_dir, "first", "src", "main.pion"), "w") as f:
    f.write('fn main() -> Int { 1 }\n')
with open(os.path.join(ws_dir, "second", "pion.toml"), "w") as f:
    f.write('[package]\nname = "app"\nversion = "0.1.0"\n')
with open(os.path.join(ws_dir, "second", "src", "main.pion"), "w") as f:
    f.write('fn main() -> Int { "bad_second" }\n')
s_ws = subprocess.Popen(
    [pionc, "check", "--server", "--package", "app", ws_dir],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    text=True, env=env_srv_cold,
)
r_ws0 = json.loads(rpc(s_ws, '{"id":"ws0"}'))
assert r_ws0["ok"] is True
# Repoint workspace member `app` from `first/` to `second/` -> reload must fail and retain `first/`
with open(os.path.join(ws_dir, "pion.toml"), "w") as f:
    f.write('[workspace]\nmembers = ["second"]\n')
r_ws_rel = json.loads(rpc(s_ws, '{"id":"ws1","reload":true}'))
assert r_ws_rel["ok"] is False and r_ws_rel["id"] == "ws1" and "protocol_error" in r_ws_rel
r_ws_after = json.loads(rpc(s_ws, '{"id":"ws2"}'))
assert r_ws_after["ok"] is True and r_ws_after["id"] == "ws2"
s_ws.stdin.close()
assert s_ws.wait(timeout=10) == 0

print("  protocol + equivalence + 64MiB + query types + reload pin: OK")
PY

# 1b. Early cut-off: answers repeated requests from the last answer (embedded
#     files read again), checks only edited bodies against the last clean full
#     check, and falls back to the full check for everything else. Every answer
#     is compared with a cold `pionc check --json` of the same sources.
python3 -S - "$PIONC" "$TMP_DIR" <<'PY'
import json
import os
import re
import shutil
import subprocess
import sys
import time

pionc = sys.argv[1]
tmp = sys.argv[2]
root = os.path.abspath(os.path.join(tmp, "cutoff"))

A = """let LOG : Array[Int] = []

pub fn bump(x : Int) -> Int {
  @@bump@@
}
"""
B = """pub fn run(world : World) -> Int {
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = bump(1)
    })
  })
  let _ = pick([true], 0, false)
  pick([1, 2], 0, 9) + clamp(5, 0, 3) + CA
}
"""
C = """pub fn pick[T](xs : Array[T], i : Int, d : T) -> T {
  @@pick@@
}
"""
V = """pub fn clamp(x : Int, lo : Int, hi : Int) -> Int {
  @@clamp@@
}

fn plain(x : Int) -> Int {
  x + 1
}
"""
K = """let CA : Int = ca()

fn ca() -> Int {
  @@ca@@
}

let CB : Int = cb()

fn cb() -> Int {
  @@cb@@
}
"""
INIT = {"bump": "x + 1", "pick": "if i < xs.length() { xs[i] } else { d }",
        "clamp": "if x < lo { lo } else if x > hi { hi } else { x }", "ca": "1", "cb": "2"}


def render(st):
    out = {}
    for name, tpl in (("a", A), ("b", B), ("c", C), ("v", V), ("k", K)):
        t = tpl
        for key, val in st.items():
            t = t.replace("@@" + key + "@@", val)
        out["src/" + name + ".pion"] = t
    return out


def write_pkg(d, files, extra=None):
    os.makedirs(os.path.join(d, "src"), exist_ok=True)
    with open(os.path.join(d, "pion.toml"), "w") as f:
        f.write('[package]\nname = "cut"\nversion = "0.1.0"\n')
    for rel, text in list(files.items()) + list((extra or {}).items()):
        with open(os.path.join(d, rel), "w") as f:
            f.write(text)


def norm(raw, d):
    doc = json.loads(raw)
    diags = json.dumps(doc["diagnostics"], separators=(",", ":"))
    for prefix in (os.path.realpath(d), d):
        diags = diags.replace(prefix + "/", "<P>/").replace(prefix, "<P>")
    return '{"ok":%s,"diagnostics":%s}' % (json.dumps(doc["ok"]), diags)


def parse_traces(stderr_text):
    out = []
    for line in stderr_text.splitlines():
        if not line.startswith("[check-server] "):
            continue
        m = re.match(r"^\[check-server\] (\S+)(?: \(([^)]*)\))?(.*)$", line)
        assert m, f"unparseable trace line: {line}"
        rec = {"path": m.group(1), "reason": m.group(2) or "", "raw": line}
        for k, v in re.findall(r"(\w+)=(\d+)", m.group(3)):
            rec[k] = int(v)
        for req_key in ("parse_calls", "checked_files", "body_checked"):
            assert req_key in rec, f"missing {req_key} in trace line: {line}"
        out.append(rec)
    return out


n_cold = [0]


def cold(files, extra=None):
    n_cold[0] += 1
    d = os.path.join(root, "cold%d" % n_cold[0])
    write_pkg(d, files, extra)
    env = dict(os.environ)
    env["PION_CACHE_DIR"] = os.path.join(root, "cas_cold")
    p = subprocess.run([pionc, "check", "--json", d], capture_output=True, text=True, env=env)
    out = norm(p.stdout.strip(), d)
    shutil.rmtree(d)
    return out


srv_dir = os.path.join(root, "srv")
write_pkg(srv_dir, render(INIT))
env = dict(os.environ)
env["PION_CACHE_DIR"] = os.path.join(root, "cas_srv")
env["PION_CHECK_SERVER_TRACE"] = "1"
srv = subprocess.Popen([pionc, "check", "--server", srv_dir], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, text=True, env=env)
expect = []
expect_meta = []


def ask(req, path, cold_files=None, cold_extra=None, parse_calls=None, reason=None, checked_files=None):
    srv.stdin.write(json.dumps(req) + "\n")
    srv.stdin.flush()
    raw = srv.stdout.readline()
    assert raw, "server exited: " + srv.stderr.read()
    expect.append(path)
    if path != "reload":
        expect_meta.append((path, parse_calls, reason, checked_files))
    if cold_files is not None:
        warm = norm(raw, srv_dir)
        want = cold(cold_files, cold_extra)
        assert warm == want, "request %d (%s): server answer differs from cold check\n  server: %s\n  cold:   %s" % (
            len(expect) - 1, req, warm, want)
    return json.loads(raw)


def overlay(st):
    return {"files": render(st)}


def edit(**kw):
    st = dict(INIT)
    st.update(kw)
    return st


base = render(INIT)
assert ask({}, "full", base, parse_calls=0, checked_files=5)["ok"] is True
ask({}, "unchanged", base, parse_calls=0, checked_files=0)
# First new body edit: only that file is parsed (once) and checked.
st = edit(bump="x + 2")
assert ask(overlay(st), "selective", render(st), parse_calls=1, checked_files=1)["ok"] is True
ask(overlay(st), "unchanged", render(st), parse_calls=0, checked_files=0)
# Back to the clean base: answered from it.
ask(overlay(INIT), "unchanged", base, parse_calls=0, checked_files=0)
# A body edit with a type error: reported by the full check, exactly.
st = edit(bump='x + "s"')
assert ask(overlay(st), "full", render(st), reason="diagnostics")["ok"] is False
# Fixed again: selective against the same clean base, parsed once.
st = edit(bump="x + 3")
assert ask(overlay(st), "selective", render(st), parse_calls=1, checked_files=1)["ok"] is True
# Signature change: falls back to full (`interface`), cold/warm identical.
st_sig = dict(INIT)
sig_files = render(st_sig)
sig_files["src/a.pion"] = sig_files["src/a.pion"].replace("pub fn bump(x : Int) -> Int", "pub fn bump(x : Int64) -> Int")
assert ask({"files": sig_files}, "full", sig_files, reason="interface")["ok"] is False
# A body that now writes a mutable global another file's `spawn` reaches.
st = edit(bump="LOG.push(1)\n  x + LOG.length()")
r = ask(overlay(st), "full", render(st))
assert r["ok"] is False and any(d["code"] == "E_NOT_SEND" or "Send" in d["message"] for d in r["diagnostics"]), r
# A generic body another file instantiates: the error is in the other file.
st = edit(pick="xs[i] + d")
r = ask(overlay(st), "full", render(st))
assert [(d["code"], os.path.basename(d["file"])) for d in r["diagnostics"]] == [("E_TYPE_MISMATCH", "b.pion")], r
# A constant initialization cycle through function bodies.
st = edit(ca="CB + 1", cb="CA + 1")
r = ask(overlay(st), "full", render(st))
assert r["ok"] is False and any(d["code"] == "E_CONST_CYCLE" for d in r["diagnostics"]), r
# Evict `bump="x + 2"` from `cs_answers` (max 8) while keeping it in `cs_iface`,
# then revisit it: selective must re-parse it fresh once (no cross-request AST).
for k in range(10, 19):
    st_ev = edit(bump=f"x + {k}")
    assert ask(overlay(st_ev), "selective", parse_calls=1, checked_files=1)["ok"] is True
st_old = edit(bump="x + 2")
assert ask(overlay(st_old), "selective", render(st_old), parse_calls=1, checked_files=1)["ok"] is True
# `include_types` is always answered by a full check, then repeated from it.
st = edit(bump="x + 4")
t1 = ask(dict(overlay(st), include_types=True), "full", render(st))
t2 = ask(dict(overlay(st), include_types=True), "unchanged", render(st), parse_calls=0, checked_files=0)
assert t1 == t2 and len(t1["types"]) == 5
# `reload` starts over.
assert ask({"reload": True}, "reload")["reloaded"] is True
ask({}, "full", base, parse_calls=0, checked_files=5)
st = edit(bump="x + 5")
ask(overlay(st), "selective", render(st), parse_calls=1, checked_files=1)

# Compile-time builtins: a repeated request reads the embedded file again.
emb_dir = os.path.join(root, "emb")
EMB = {"src/e.pion": 'let TABLE : String = include_str("t.txt")\n\npub fn n() -> Int {\n  TABLE.length()\n}\n',
       "src/f.pion": "pub fn g() -> Int {\n  n() + 1\n}\n"}
write_pkg(emb_dir, EMB, {"src/t.txt": "abc\n"})
srv.stdin.write(json.dumps({"quit": True}) + "\n")
srv.stdin.flush()
srv.stdout.readline()
srv.wait(timeout=30)
traces = parse_traces(srv.stderr.read())
paths = [t["path"] for t in traces]
want_paths = [p for p in expect if p != "reload"]
assert paths == want_paths, "paths %s, expected %s" % (paths, want_paths)
for idx, (t, (wp, wparse, wreason, wchecked)) in enumerate(zip(traces, expect_meta)):
    assert t["path"] == wp, f"trace {idx}: {t}"
    if wparse is not None:
        assert t["parse_calls"] == wparse, f"trace {idx}: expected parse_calls={wparse}, got {t['raw']}"
    if wreason is not None:
        assert t["reason"] == wreason, f"trace {idx}: expected reason={wreason}, got {t['raw']}"
    if wchecked is not None:
        assert t["checked_files"] == wchecked, f"trace {idx}: expected checked_files={wchecked}, got {t['raw']}"
print("  trace work counts (first selective parse_calls=1, repeat=0, eviction re-parse=1, sig/generic/err fallbacks): OK")

srv_dir = emb_dir
srv = subprocess.Popen([pionc, "check", "--server", emb_dir], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, text=True, env=env)
expect = []
expect_meta = []
assert ask({}, "full", EMB, {"src/t.txt": "abc\n"})["ok"] is True
os.remove(os.path.join(emb_dir, "src", "t.txt"))
r = ask({}, "unchanged", EMB, parse_calls=0, checked_files=0)
assert r["ok"] is False, r
with open(os.path.join(emb_dir, "src", "t.txt"), "w") as f:
    f.write("abcd\n")
assert ask({}, "unchanged", EMB, {"src/t.txt": "abcd\n"}, parse_calls=0, checked_files=0)["ok"] is True
# A body edit in a package with compile-time builtins: full check.
st = dict(EMB)
st["src/f.pion"] = "pub fn g() -> Int {\n  n() + 2\n}\n"
assert ask({"files": st}, "full", st, {"src/t.txt": "abcd\n"})["ok"] is True
srv.stdin.write(json.dumps({"quit": True}) + "\n")
srv.stdin.flush()
srv.stdout.readline()
srv.wait(timeout=30)
emb_traces = parse_traces(srv.stderr.read())
paths = [t["path"] for t in emb_traces]
assert paths == expect, "paths %s, expected %s" % (paths, expect)
for idx, (t, (wp, wparse, wreason, wchecked)) in enumerate(zip(emb_traces, expect_meta)):
    if wparse is not None:
        assert t["parse_calls"] == wparse, f"emb trace {idx}: expected parse_calls={wparse}, got {t['raw']}"
    if wchecked is not None:
        assert t["checked_files"] == wchecked, f"emb trace {idx}: expected checked_files={wchecked}, got {t['raw']}"

# Zero-slope work budget: fixed 2-file package at 16 vs 128 non-generic functions.
def run_scale_case(total_fns):
    sd = os.path.join(root, f"scale_{total_fns}")
    edited_v0 = "pub fn target(x : Int) -> Int {\n  x + 1\n}\n"
    edited_v1 = "pub fn target(x : Int) -> Int {\n  x + 2\n}\n"
    bulk_lines = [f"pub fn f{i}(x : Int) -> Int {{ x + target({i}) }}" for i in range(total_fns - 1)]
    bulk = "\n".join(bulk_lines) + "\n"
    files_v0 = {"src/edited.pion": edited_v0, "src/bulk.pion": bulk}
    files_v1 = {"src/edited.pion": edited_v1, "src/bulk.pion": bulk}
    write_pkg(sd, files_v0)
    sc_env = dict(os.environ, PION_CACHE_DIR=os.path.join(root, f"cas_scale_{total_fns}"), PION_CHECK_SERVER_TRACE="1")
    sp = subprocess.Popen([pionc, "check", "--server", sd], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True, env=sc_env)
    def srpc(obj):
        sp.stdin.write(json.dumps(obj) + "\n")
        sp.stdin.flush()
        raw = sp.stdout.readline()
        assert raw, f"scale server exited: {sp.stderr.read()}"
        return raw
    r0 = json.loads(srpc({}))
    assert r0["ok"] is True, r0
    raw1 = srpc({"files": {"src/edited.pion": edited_v1}})
    assert json.loads(raw1)["ok"] is True, raw1
    assert norm(raw1, sd) == cold(files_v1)
    r2 = json.loads(srpc({"files": {"src/edited.pion": edited_v1}}))
    assert r2["ok"] is True, r2
    sp.stdin.write('{"quit":true}\n')
    sp.stdin.flush()
    sp.stdout.readline()
    assert sp.wait(timeout=30) == 0
    ts = parse_traces(sp.stderr.read())
    assert [t["path"] for t in ts] == ["full", "selective", "unchanged"], ts
    assert ts[2]["parse_calls"] == 0 and ts[2]["checked_files"] == 0 and ts[2]["body_checked"] == 0, ts[2]
    return ts[1]

s16 = run_scale_case(16)
s128 = run_scale_case(128)
assert s16["parse_calls"] == s128["parse_calls"] == 1, (s16, s128)
assert s16["checked_files"] == s128["checked_files"] == 1, (s16, s128)
assert s16["body_checked"] == s128["body_checked"] == 1, (s16, s128)
print(
    f"  zero-slope work budget (16 vs 128 fns): "
    f"16fn=[parse={s16['parse_calls']}, files={s16['checked_files']}, bodies={s16['body_checked']}, us={s16['us']}] "
    f"128fn=[parse={s128['parse_calls']}, files={s128['checked_files']}, bodies={s128['body_checked']}, us={s128['us']}]: OK"
)

# Error-path coverage: type error in a function called from multiple files/sites.
ed = os.path.join(root, "err_path")
callee_ok = "pub fn shared_fn(x : Int) -> Int {\n  x + 1\n}\n"
callee_err = 'pub fn shared_fn(x : Int) -> Int {\n  x + "bad"\n}\n'
callee_fix = "pub fn shared_fn(x : Int) -> Int {\n  x + 2\n}\n"
err_files = {"src/callee.pion": callee_ok}
for ci in range(1, 4):
    err_files[f"src/c{ci}.pion"] = (
        f"pub fn call_{ci}(n : Int) -> Int {{\n"
        f"  shared_fn(n) + shared_fn(n + 1) + shared_fn(n + 2)\n"
        f"}}\n"
    )
write_pkg(ed, err_files)
err_env = dict(os.environ, PION_CACHE_DIR=os.path.join(root, "cas_err"), PION_CHECK_SERVER_TRACE="1")
ep = subprocess.Popen([pionc, "check", "--server", ed], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.PIPE, text=True, env=err_env)
def erpc(obj):
    t0 = time.monotonic()
    ep.stdin.write(json.dumps(obj) + "\n")
    ep.stdin.flush()
    raw = ep.stdout.readline()
    dt_ms = (time.monotonic() - t0) * 1000.0
    assert raw, f"err server exited: {ep.stderr.read()}"
    return raw, dt_ms

raw_e0, _ = erpc({})
assert json.loads(raw_e0)["ok"] is True
raw_err, err_ms = erpc({"files": {"src/callee.pion": callee_err}})
err_doc = json.loads(raw_err)
assert err_doc["ok"] is False and len(err_doc["diagnostics"]) > 0, err_doc
err_files_bad = dict(err_files, **{"src/callee.pion": callee_err})
assert norm(raw_err, ed) == cold(err_files_bad), f"err-path diag mismatch: {raw_err}"
raw_fix, fix_ms = erpc({"files": {"src/callee.pion": callee_fix}})
assert json.loads(raw_fix)["ok"] is True, raw_fix
err_files_fix = dict(err_files, **{"src/callee.pion": callee_fix})
assert norm(raw_fix, ed) == cold(err_files_fix)
ep.stdin.write('{"quit":true}\n')
ep.stdin.flush()
ep.stdout.readline()
assert ep.wait(timeout=30) == 0
et = parse_traces(ep.stderr.read())
assert [t["path"] for t in et] == ["full", "full", "selective"], et
assert et[1]["reason"] == "diagnostics", et[1]
assert et[2]["parse_calls"] == 1 and et[2]["checked_files"] == 1 and et[2]["body_checked"] == 1, et[2]
print(
    f"  error path (9 call sites across 3 files): err_wall={err_ms:.2f}ms trace=[{et[1]['raw']}] "
    f"fix_wall={fix_ms:.2f}ms trace=[{et[2]['raw']}]: OK"
)
print("  early cut-off (unchanged / selective / full fallbacks, embedded files re-read): OK")
PY

# 1c. What a callee's body proves about a lock callback that calls it: an edit of
#     that body alone must change the answer for the caller, in the same file, in
#     another file and in another package, for a warm `pionc check`, the check
#     server and a warm `pionc build`, and back. Compared with a cold check.
python3 - "$PIONC" "$TMP_DIR" <<'PY'
import json
import os
import re
import shutil
import subprocess
import sys

pionc = sys.argv[1]
root = os.path.abspath(os.path.join(sys.argv[2], "lockinc"))

DECLS = """pub struct Bag { pub id : Int, pub mut m : Map[String, Int], pub mut kids : Array[Bag] }
pub struct Two { pub mut a : Bag, pub mut b : Bag }
pub trait Sink { fn take(self : Self, b : Bag) -> Unit }
pub struct Log { pub mut n : Int }
"""
# What the lock callbacks call. Each body has one harmless and one harmful version.
CALLEES = """let KEEP : Array[Bag] = []

pub fn new_bag() -> Bag { Bag::{ id: 0, m: Map::new(), kids: [] } }

pub fn made(o : Bag) -> Bag {
  @@made@@
}

pub fn got(n : Int) -> Bag {
  @@got@@
}

pub fn far(b : Bag) -> Unit { near(b) }

fn near(b : Bag) -> Unit {
  @@near@@
}

pub fn each(t : Two, f : (Bag) -> Unit) -> Unit {
  @@each@@
}

impl Eq for Bag {
  fn equal(self : Bag, other : Bag) -> Bool {
    @@equal@@
  }
}

impl Sink for Log {
  fn take(self : Log, b : Bag) -> Unit {
    @@take@@
  }
}

pub fn give[S : Sink](s : S, b : Bag) -> Unit { s.take(b) }
"""
CALLERS = """pub fn use_made(g : Mutex[@Two], o : @Bag) -> Unit { g.with_lock(fn(v) { let t = @made(o); t.m = v.a.m }) }
pub fn use_got(g : Mutex[@Two]) -> Unit { g.with_lock(fn(v) { let t = @got(1); t.m = v.a.m }) }
pub fn use_far(g : Mutex[@Two]) -> Unit { g.with_lock(fn(v) { @far(v.a) }) }
pub fn use_each(g : Mutex[@Two]) -> Unit { g.with_lock(fn(v) { @each(v, fn(b) { b.m = v.a.m }) }) }
pub fn use_equal(g : Mutex[@Two]) -> Bool { g.with_lock(fn(v) { v.a == v.b }) }
pub fn use_take(g : Mutex[@Two]) -> Unit { g.with_lock(fn(v) { @give(@Log::{ n: 0 }, v.a) }) }

fn main(world : World) -> Unit {
  let o = @new_bag()
  let g = Mutex::new(@Two::{ a: @new_bag(), b: @new_bag() })
  use_made(g, o)
  use_got(g)
  use_far(g)
  use_each(g)
  let same = use_equal(g)
  use_take(g)
  io_println(world, same.to_string())
}
"""
GOOD = {"made": "Bag::{ id: o.id, m: Map::new(), kids: [] }", "got": "ignore(n)\n  new_bag()", "near": "ignore(b.id)",
        "each": "f(t.b)", "equal": "self.id == other.id", "take": "self.n = self.n + b.id"}
BAD = {"made": "o", "got": "ignore(n)\n  KEEP[0]", "near": "KEEP.push(b)",
       "each": "f(t.b)\n  f(KEEP[0])", "equal": "KEEP.push(other)\n    self.id == other.id", "take": "KEEP.push(b)"}


def callees(st):
    out = CALLEES
    for k, v in st.items():
        out = out.replace("@@" + k + "@@", v)
    return out


def files(layout, st):
    pkg = '[package]\nname = "%s"\nversion = "0.1.0"\n'
    if layout == "package":
        return {"dep/pion.toml": pkg % "dep", "dep/src/lib.pion": DECLS + callees(st),
                "app/pion.toml": pkg % "app" + '\n[dependencies]\ndep = { path = "../dep" }\n',
                "app/src/main.pion": 'import "dep" as d\n\n' + CALLERS.replace("@", "d::")}
    main = CALLERS.replace("@", "")
    if layout == "file":
        return {"app/pion.toml": pkg % "app", "app/src/main.pion": DECLS + callees(st) + main}
    return {"app/pion.toml": pkg % "app", "app/src/decls.pion": DECLS, "app/src/lib.pion": callees(st), "app/src/main.pion": main}


def write(d, fs):
    for rel, text in fs.items():
        p = os.path.join(d, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        if not os.path.exists(p) or open(p).read() != text:
            with open(p, "w") as f:
                f.write(text)


def norm(text, d):
    for prefix in (os.path.realpath(d), d):
        text = text.replace(prefix + "/", "<P>/")
    return text


def check(d, cas):
    p = subprocess.run([pionc, "check", "--json", os.path.join(d, "app")], capture_output=True, text=True,
                       env=dict(os.environ, PION_CACHE_DIR=cas))
    doc = json.loads(p.stdout)
    return [doc["ok"], json.loads(norm(json.dumps(doc["diagnostics"]), d))]


def build(d, cas):
    p = subprocess.run([pionc, "build", "--json", "-o", os.path.join(d, "out.bin"), os.path.join(d, "app")],
                       capture_output=True, text=True, env=dict(os.environ, PION_CACHE_DIR=cas))
    return [p.returncode == 0, sorted(set(re.findall(r'"code":"(E_[A-Z_]+)"', p.stdout + p.stderr))), norm(p.stdout + p.stderr, d)]


n = 0
for layout in ("file", "files", "package"):
    d = os.path.join(root, layout)
    cas = os.path.join(root, "cas_" + layout)
    write(d, files(layout, GOOD))
    srv = subprocess.Popen([pionc, "check", "--server", os.path.join(d, "app")], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, text=True, env=dict(os.environ, PION_CACHE_DIR=os.path.join(root, "cas_srv_" + layout)))

    def ask(fs):
        # Sources of the package go along with the request; a dependency is read again.
        if layout == "package":
            srv.stdin.write('{"reload":true}\n')
            srv.stdin.flush()
            srv.stdout.readline()
        req = {"files": {k[4:]: v for k, v in fs.items() if k.startswith("app/src/")}}
        srv.stdin.write(json.dumps(req) + "\n")
        srv.stdin.flush()
        doc = json.loads(srv.stdout.readline())
        return [doc["ok"], json.loads(norm(json.dumps(doc["diagnostics"]), d))]

    steps = [("start", GOOD)]
    for k in GOOD:
        steps += [(k, dict(GOOD, **{k: BAD[k]})), (k + " back", GOOD)]
    for name, st in steps:
        fs = files(layout, st)
        write(d, fs)
        cold = os.path.join(root, "cold")
        write(cold, fs)
        harmful = st is not GOOD
        want = check(cold, os.path.join(root, "cas_cold"))
        shutil.rmtree(os.path.join(root, "cas_cold"))
        at = "%s, %s" % (layout, name)
        assert want[0] is not harmful, "%s: cold check %s" % (at, want)
        if harmful:
            assert {x["code"] for x in want[1]} == {"E_NOT_SEND"}, "%s: cold check %s" % (at, want)
        got = check(d, cas)
        assert got == want, "%s: check after an edit\n  %s\n  cold:\n  %s" % (at, got, want)
        got = ask(fs)
        assert got == want, "%s: check server after an edit\n  %s\n  cold:\n  %s" % (at, got, want)
        got = build(d, cas)
        assert got[0] is not harmful and got[1] == (["E_NOT_SEND"] if harmful else []), "%s: build after an edit %s" % (at, got)
        shutil.rmtree(cold)
        n += 1
    srv.stdin.write('{"quit":true}\n')
    srv.stdin.flush()
    srv.wait(timeout=30)
print("  lock checks after an edit of a callee's body: %d steps like a cold check: OK" % n)
PY

# 1d. Whole-workspace resident incremental checking (`pionc check --server <ws_dir>` without `--package`):
#     auto-detect, --package backward compat, Level 0 unchanged & live embed re-read,
#     Level 1 early cut-off trace assertions, leaf/hub/sig-break parity vs cold CLI,
#     multi-file cross-package edits, removed/full_replace, include_tests + dev-deps + test_only,
#     include_types + 3-state filter_files, path/security validation, atomic reload add/remove members.
python3 -S - "$PIONC" "$TMP_DIR" <<'PY'
import json
import os
import re
import shutil
import subprocess
import sys

pionc = sys.argv[1]
root = os.path.abspath(os.path.join(sys.argv[2], "ws_server"))
os.makedirs(root, exist_ok=True)


def write_file(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def norm_diags(diags, d):
    s = json.dumps(diags, separators=(",", ":"))
    for prefix in (os.path.realpath(d), d):
        s = s.replace(prefix + "/", "<WS>/").replace(prefix, "<WS>")
    return s


def parse_ws_traces(stderr_text):
    out = []
    for line in stderr_text.splitlines():
        if not line.startswith("[check-server] ws-"):
            continue
        m = re.match(r"^\[check-server\] (ws-\S+)(.*)$", line)
        assert m, f"unparseable ws trace: {line}"
        rec = {"path": m.group(1), "raw": line}
        for k, v in re.findall(r"(\w+)=(\d+)", m.group(2)):
            rec[k] = int(v)
        out.append(rec)
    return out


def make_ws(d):
    if os.path.exists(d):
        shutil.rmtree(d)
    write_file(os.path.join(d, "pion.toml"),
               '[workspace]\nmembers = ["pkg_core", "pkg_mid", "pkg_app"]\n')
    write_file(os.path.join(d, "pkg_core", "pion.toml"),
               '[package]\nname = "pkg_core"\nversion = "0.1.0"\n')
    write_file(os.path.join(d, "pkg_core", "src", "lib.pion"),
               'fn helper(x : Int) -> Int {\n  x + 1\n}\n'
               'pub fn core_val(x : Int) -> Int {\n  helper(x) * 2\n}\n')
    write_file(os.path.join(d, "pkg_core", "tests", "core_test.pion"),
               'test "core_ok" { debug_assert(core_val(1) == 4, "core") }\n')

    write_file(os.path.join(d, "pkg_mid", "pion.toml"),
               '[package]\nname = "pkg_mid"\nversion = "0.1.0"\n\n'
               '[dependencies]\npkg_core = { path = "../pkg_core" }\n')
    write_file(os.path.join(d, "pkg_mid", "src", "lib.pion"),
               'import "pkg_core" as core\n'
               'pub fn mid_val(x : Int) -> Int {\n  core::core_val(x) + 10\n}\n')

    write_file(os.path.join(d, "pkg_dev", "pion.toml"),
               '[package]\nname = "pkg_dev"\nversion = "0.1.0"\n')
    write_file(os.path.join(d, "pkg_dev", "src", "lib.pion"),
               'pub fn dev_expect() -> Int { 14 }\n')

    write_file(os.path.join(d, "pkg_app", "pion.toml"),
               '[package]\nname = "pkg_app"\nversion = "0.1.0"\n\n'
               '[dependencies]\npkg_mid = { path = "../pkg_mid" }\n\n'
               '[dev-dependencies]\npkg_dev = { path = "../pkg_dev" }\n')
    write_file(os.path.join(d, "pkg_app", "src", "main.pion"),
               'import "pkg_mid" as mid\n'
               'pub fn app_val(x : Int) -> Int {\n  mid::mid_val(x)\n}\n'
               'fn main() -> Int { app_val(2) }\n')
    write_file(os.path.join(d, "pkg_app", "tests", "app_test.pion"),
               'import "pkg_dev" as dv\n'
               'test "app_ok" { debug_assert(app_val(1) == dv::dev_expect(), "app") }\n')


def cold_ws(base_files_override, include_tests=False, cas_tag="cold"):
    d = os.path.join(root, f"cold_{cas_tag}")
    make_ws(d)
    for rel, text in base_files_override.items():
        p = os.path.join(d, rel)
        if text is None:
            if os.path.exists(p):
                os.remove(p)
        else:
            write_file(p, text)
    env = dict(os.environ, PION_CACHE_DIR=os.path.join(root, f"cas_{cas_tag}"))
    if os.path.exists(env["PION_CACHE_DIR"]):
        shutil.rmtree(env["PION_CACHE_DIR"])
    cmd = [pionc, "check", "--workspace", "--json"]
    if include_tests:
        cmd.append("--include-tests")
    p = subprocess.run(cmd, cwd=d, capture_output=True, text=True, env=env)
    doc = json.loads(p.stdout)
    res = (doc["ok"], norm_diags(doc["diagnostics"], d))
    shutil.rmtree(d)
    return res


ws = os.path.join(root, "ws")
make_ws(ws)
cas_srv = os.path.join(root, "cas_srv")
env_srv = dict(os.environ, PION_CACHE_DIR=cas_srv, PION_CHECK_SERVER_TRACE="1")


def start_ws_srv(extra=None, cas_dir=None):
    e = dict(env_srv, PION_CACHE_DIR=cas_dir or cas_srv)
    return subprocess.Popen(
        [pionc, "check", "--server"] + (extra or []) + [ws],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        text=True, env=e,
    )


def rpc(proc, obj):
    proc.stdin.write((obj if isinstance(obj, str) else json.dumps(obj)) + "\n")
    proc.stdin.flush()
    raw = proc.stdout.readline()
    assert raw, f"ws server exited early: {proc.stderr.read()}"
    return json.loads(raw), raw


# (1) Backward compat: explicit `--package pkg_app` stays single-package mode (accepts `src/main.pion`)
s_single = start_ws_srv(["--package", "pkg_app"], cas_dir=os.path.join(root, "cas_single"))
r_sp0, _ = rpc(s_single, {"id": "sp0", "include_types": True})
assert r_sp0["ok"] is True and [f["file"] for f in r_sp0["types"]] == ["src/main.pion"], r_sp0
rpc(s_single, {"quit": True})
assert s_single.wait(timeout=15) == 0

# (2) Whole-workspace mode (no `--package`)
core_base = open(os.path.join(ws, "pkg_core", "src", "lib.pion")).read()
core_body_ok = 'fn helper(x : Int) -> Int {\n  x + 2\n}\npub fn core_val(x : Int) -> Int {\n  helper(x) * 2\n}\n'
core_body_err = 'fn helper(x : Int) -> Int {\n  let bad : Int = "oops"\n  bad\n}\npub fn core_val(x : Int) -> Int {\n  helper(x) * 2\n}\n'
core_sig_break = 'fn helper(x : Int) -> Int {\n  x + 1\n}\npub fn core_val(x : Int, y : Int) -> Int {\n  helper(x) + y\n}\n'
app_base = open(os.path.join(ws, "pkg_app", "src", "main.pion")).read()
app_err = 'import "pkg_mid" as mid\npub fn app_val(x : Int) -> Int {\n  let s : String = mid::mid_val(x)\n  0\n}\nfn main() -> Int { app_val(2) }\n'
app_test_base = open(os.path.join(ws, "pkg_app", "tests", "app_test.pion")).read()
app_test_err = 'import "pkg_dev" as dv\ntest "app_ok" { debug_assert(app_val("bad") == dv::dev_expect(), "app") }\n'
dev_sig_break = 'pub fn dev_expect() -> String { "14" }\n'

srv = start_ws_srv()
expected_traces = []

# Initial check (cold; 3 prod members loaded & checked; `pkg_dev` is loaded lazily only when include_tests=true)
r0, _ = rpc(srv, {"id": "w0"})
assert r0["ok"] is True and r0["diagnostics"] == [], r0
expected_traces.append(("ws-inc", {"pkgs": 3, "dirty": 3, "checked_pkgs": 3}))

# Level 0 zero-change hit
r1, _ = rpc(srv, {"id": "w1"})
assert r1["ok"] is True and r1["diagnostics"] == []
expected_traces.append(("ws-unchanged", {"checked_pkgs": 0, "parse_calls": 0, "checked_files": 0, "body_checked": 0}))

# Level 0 baseline-equivalent overlay hit
r2, _ = rpc(srv, {"id": "w2", "files": {"pkg_core/src/lib.pion": core_base}})
assert r2["ok"] is True
expected_traces.append(("ws-unchanged", {"checked_pkgs": 0, "parse_calls": 0, "checked_files": 0}))

# Leaf error & fix + cold parity
r_le, _ = rpc(srv, {"id": "le", "files": {"pkg_app/src/main.pion": app_err}})
assert r_le["ok"] is False and len(r_le["diagnostics"]) > 0
assert (r_le["ok"], norm_diags(r_le["diagnostics"], ws)) == cold_ws({"pkg_app/src/main.pion": app_err}, cas_tag="le")
expected_traces.append(("ws-inc", {"dirty": 1, "checked_pkgs": 1}))

r_lf, _ = rpc(srv, {"id": "lf", "files": {"pkg_app/src/main.pion": app_base}})
assert r_lf["ok"] is True
expected_traces.append(("ws-unchanged", {"checked_pkgs": 0}))

# Hub internal body edit -> Level 1 early cut-off (downstream NOT rechecked!)
r_hb, _ = rpc(srv, {"id": "hb", "files": {"pkg_core/src/lib.pion": core_body_ok}})
assert r_hb["ok"] is True
expected_traces.append(("ws-inc", {"dirty": 1, "cutoff": 1, "checked_pkgs": 1, "parse_calls": 1}))

# Hub body error -> downstream rechecks cleanly, matches cold CLI
r_he, _ = rpc(srv, {"id": "he", "files": {"pkg_core/src/lib.pion": core_body_err}})
assert r_he["ok"] is False
assert (r_he["ok"], norm_diags(r_he["diagnostics"], ws)) == cold_ws({"pkg_core/src/lib.pion": core_body_err}, cas_tag="he")
expected_traces.append(("ws-inc", {"dirty": 3, "checked_pkgs": 3}))

# Hub signature break -> transitive downstream errors, matches cold CLI
r_hs, _ = rpc(srv, {"id": "hs", "files": {"pkg_core/src/lib.pion": core_sig_break}})
assert r_hs["ok"] is False
assert (r_hs["ok"], norm_diags(r_hs["diagnostics"], ws)) == cold_ws({"pkg_core/src/lib.pion": core_sig_break}, cas_tag="hs")
expected_traces.append(("ws-inc", {"dirty": 3, "checked_pkgs": 3}))

# Restore hub signature
r_hf, _ = rpc(srv, {"id": "hf"})
assert r_hf["ok"] is True
expected_traces.append(("ws-unchanged", {"checked_pkgs": 0}))

# Multi-file simultaneous cross-package edits (core body err + app err; core & mid hit cache from `he`, only app rechecks)
r_multi, _ = rpc(srv, {"id": "multi", "files": {"pkg_core/src/lib.pion": core_body_err, "pkg_app/src/main.pion": app_err}})
assert r_multi["ok"] is False
assert (r_multi["ok"], norm_diags(r_multi["diagnostics"], ws)) == cold_ws(
    {"pkg_core/src/lib.pion": core_body_err, "pkg_app/src/main.pion": app_err}, cas_tag="multi")
expected_traces.append(("ws-inc", {"dirty": 1, "checked_pkgs": 1}))

# `removed` existing file -> downstream error matches cold CLI
r_rem, _ = rpc(srv, {"id": "rem", "removed": ["pkg_core/src/lib.pion"]})
assert r_rem["ok"] is False
assert (r_rem["ok"], norm_diags(r_rem["diagnostics"], ws)) == cold_ws({"pkg_core/src/lib.pion": None}, cas_tag="rem")
expected_traces.append(("ws-inc", {"dirty": 3, "checked_pkgs": 3}))

# `removed` test file while include_tests=false -> protocol_error
r_rem_t, _ = rpc(srv, {"id": "rem_t", "removed": ["pkg_app/tests/app_test.pion"]})
assert r_rem_t["ok"] is False and "protocol_error" in r_rem_t, r_rem_t

# `full_replace: true` replaces editable workspace files with provided set
r_fr, _ = rpc(srv, {"id": "fr", "full_replace": True, "files": {"pkg_core/src/lib.pion": core_base}})
assert r_fr["ok"] is True
expected_traces.append(("ws-inc", {}))

# `include_tests: true` toggling, test overlay error, dev-dep break, hub body err skipping downstream tests
r_t0, _ = rpc(srv, {"id": "t0", "include_tests": True})
assert r_t0["ok"] is True
expected_traces.append(("ws-inc", {}))

r_te, _ = rpc(srv, {"id": "te", "include_tests": True, "files": {"pkg_app/tests/app_test.pion": app_test_err}})
assert r_te["ok"] is False
assert (r_te["ok"], norm_diags(r_te["diagnostics"], ws)) == cold_ws(
    {"pkg_app/tests/app_test.pion": app_test_err}, include_tests=True, cas_tag="te")
expected_traces.append(("ws-inc", {}))

r_dv_off, _ = rpc(srv, {"id": "dv_off", "include_tests": False, "files": {"pkg_dev/src/lib.pion": dev_sig_break}})
assert r_dv_off["ok"] is False and "protocol_error" in r_dv_off, r_dv_off

r_dv_off_ok, _ = rpc(srv, {"id": "dv_off_ok", "include_tests": False})
assert r_dv_off_ok["ok"] is True, r_dv_off_ok
expected_traces.append(("ws-unchanged", {"checked_pkgs": 0}))

r_dv_on, _ = rpc(srv, {"id": "dv_on", "include_tests": True, "files": {"pkg_dev/src/lib.pion": dev_sig_break}})
assert r_dv_on["ok"] is False
assert (r_dv_on["ok"], norm_diags(r_dv_on["diagnostics"], ws)) == cold_ws(
    {"pkg_dev/src/lib.pion": dev_sig_break}, include_tests=True, cas_tag="dv")
expected_traces.append(("ws-inc", {}))

r_he_t, _ = rpc(srv, {"id": "he_t", "include_tests": True, "files": {"pkg_core/src/lib.pion": core_body_err}})
assert r_he_t["ok"] is False
assert (r_he_t["ok"], norm_diags(r_he_t["diagnostics"], ws)) == cold_ws(
    {"pkg_core/src/lib.pion": core_body_err}, include_tests=True, cas_tag="he_t")
expected_traces.append(("ws-inc", {"dirty": 3, "parse_calls": 1}))

# `include_types: true` + 3-state `filter_files`
r_ty_all, _ = rpc(srv, {"id": "ty_all", "include_types": True})
assert r_ty_all["ok"] is True
ty_files = sorted(f["file"] for f in r_ty_all["types"])
assert ty_files == ["pkg_app/src/main.pion", "pkg_core/src/lib.pion", "pkg_mid/src/lib.pion"], ty_files
ty_all_trace_idx = len(expected_traces)
expected_traces.append(("ws-inc", {}))

r_ty_rep, _ = rpc(srv, {"id": "ty_rep", "include_types": True})
assert r_ty_rep == r_ty_all or r_ty_rep["types"] == r_ty_all["types"]
expected_traces.append(("ws-unchanged", {"checked_pkgs": 0}))

r_ty_empty, _ = rpc(srv, {"id": "ty_empty", "include_types": True, "filter_files": []})
assert r_ty_empty["ok"] is True and r_ty_empty["types"] == []
expected_traces.append(("ws-inc", {}))

r_ty_one, _ = rpc(srv, {"id": "ty_one", "include_types": True, "filter_files": ["pkg_mid/src/lib.pion"]})
assert r_ty_one["ok"] is True and [f["file"] for f in r_ty_one["types"]] == ["pkg_mid/src/lib.pion"]
expected_traces.append(("ws-inc", {}))

# Security & protocol validation
bad_paths = [
    "../escape.pion",
    "/abs/lib.pion",
    "pkg_core/src/",
    "C:/pkg_core/src/lib.pion",
    "pkg_core\\src\\lib.pion",
    "pkg_core/pion.toml",
    "pkg_core//src/lib.pion",
    "unknown_pkg/src/lib.pion",
]
for bp in bad_paths:
    rb, _ = rpc(srv, {"id": "bp", "files": {bp: "fn x() -> Int { 1 }\n"}})
    assert rb["ok"] is False and "protocol_error" in rb, f"expected protocol_error for {bp}, got {rb}"

# Case-insensitive collisions (prod & test_only when include_tests=true)
r_ci_p, _ = rpc(srv, {"id": "cip", "files": {"pkg_core/src/LIB.pion": core_base}})
assert r_ci_p["ok"] is False and "protocol_error" in r_ci_p, r_ci_p
r_ci_d, _ = rpc(srv, {"id": "cid", "include_tests": True, "files": {"pkg_dev/src/LIB.pion": 'pub fn dev_expect() -> Int { 1 }\n'}})
assert r_ci_d["ok"] is False and "protocol_error" in r_ci_d, r_ci_d

# Atomic reload: broken pion.toml retains old snapshot
orig_toml = open(os.path.join(ws, "pion.toml")).read()
write_file(os.path.join(ws, "pion.toml"), "invalid toml [[[")
r_rbad, _ = rpc(srv, {"id": "rbad", "reload": True})
assert r_rbad["ok"] is False and "protocol_error" in r_rbad
r_after_rbad, _ = rpc(srv, {"id": "after_rbad"})
assert r_after_rbad["ok"] is True
expected_traces.append(("ws-unchanged", {"checked_pkgs": 0}))

# Atomic reload: switching virtual workspace -> single package must fail & retain snapshot
write_file(os.path.join(ws, "pion.toml"), '[package]\nname = "single"\nversion = "0.1.0"\n')
r_rmode, _ = rpc(srv, {"id": "rmode", "reload": True})
assert r_rmode["ok"] is False and "protocol_error" in r_rmode, r_rmode
r_after_rmode, _ = rpc(srv, {"id": "after_rmode"})
assert r_after_rmode["ok"] is True
expected_traces.append(("ws-unchanged", {"checked_pkgs": 0}))

# Reload adding member `pkg_extra` with a type error
write_file(os.path.join(ws, "pkg_extra", "pion.toml"), '[package]\nname = "pkg_extra"\nversion = "0.1.0"\n')
write_file(os.path.join(ws, "pkg_extra", "src", "lib.pion"), 'pub fn ex() -> Int { "not_int" }\n')
write_file(os.path.join(ws, "pion.toml"),
           '[workspace]\nmembers = ["pkg_core", "pkg_mid", "pkg_app", "pkg_extra"]\n')
r_radd, _ = rpc(srv, {"id": "radd", "reload": True})
assert r_radd["ok"] is True and r_radd["reloaded"] is True
r_radd_chk, _ = rpc(srv, {"id": "radd_chk"})
assert r_radd_chk["ok"] is False and any("pkg_extra" in d.get("file", "") for d in r_radd_chk["diagnostics"]), r_radd_chk
expected_traces.append(("ws-inc", {"pkgs": 4}))

r_radd_fix, _ = rpc(srv, {"id": "radd_fix", "files": {"pkg_extra/src/lib.pion": "pub fn ex() -> Int { 7 }\n"}})
assert r_radd_fix["ok"] is True
expected_traces.append(("ws-inc", {"dirty": 1, "checked_pkgs": 1}))

# Reload removing member `pkg_extra` -> overlay rejected as unknown package
write_file(os.path.join(ws, "pion.toml"), orig_toml)
r_rrm, _ = rpc(srv, {"id": "rrm", "reload": True})
assert r_rrm["ok"] is True and r_rrm["reloaded"] is True
r_rrm_bad, _ = rpc(srv, {"id": "rrm_bad", "files": {"pkg_extra/src/lib.pion": "pub fn ex() -> Int { 7 }\n"}})
assert r_rrm_bad["ok"] is False and "protocol_error" in r_rrm_bad, r_rrm_bad

rpc(srv, {"quit": True})
assert srv.wait(timeout=15) == 0
traces = parse_ws_traces(srv.stderr.read())
assert len(traces) == len(expected_traces), f"trace count {len(traces)} != {len(expected_traces)}\n{traces}"
for idx, (got, (want_path, want_kv)) in enumerate(zip(traces, expected_traces)):
    assert got["path"] == want_path, f"trace {idx}: expected {want_path}, got {got['raw']}"
    for k, v in want_kv.items():
        assert got.get(k) == v, f"trace {idx}: expected {k}={v}, got {got['raw']}"
# P2-3: `include_types: true` query work must be accounted in trace counts.
assert traces[ty_all_trace_idx]["checked_files"] >= 3, traces[ty_all_trace_idx]
assert traces[ty_all_trace_idx]["body_checked"] >= 1, traces[ty_all_trace_idx]

# (3) Live embed_reqs re-read/flip in whole-workspace mode
emb_ws = os.path.join(root, "emb_ws")
write_file(os.path.join(emb_ws, "pion.toml"), '[workspace]\nmembers = ["e_core", "e_app"]\n')
write_file(os.path.join(emb_ws, "e_core", "pion.toml"), '[package]\nname = "e_core"\nversion = "0.1.0"\n')
write_file(os.path.join(emb_ws, "e_core", "src", "lib.pion"),
           'let DATA : String = include_str("t.txt")\npub fn dlen() -> Int { DATA.length() }\n')
write_file(os.path.join(emb_ws, "e_core", "src", "t.txt"), "hello\n")
write_file(os.path.join(emb_ws, "e_app", "pion.toml"),
           '[package]\nname = "e_app"\nversion = "0.1.0"\n\n[dependencies]\ne_core = { path = "../e_core" }\n')
write_file(os.path.join(emb_ws, "e_app", "src", "main.pion"),
           'import "e_core" as ec\nfn main() -> Int { ec::dlen() }\n')

s_emb = subprocess.Popen(
    [pionc, "check", "--server", emb_ws],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    text=True, env=dict(os.environ, PION_CACHE_DIR=os.path.join(root, "cas_emb")),
)
assert rpc(s_emb, {"id": "e0"})[0]["ok"] is True
assert rpc(s_emb, {"id": "e1"})[0]["ok"] is True
os.remove(os.path.join(emb_ws, "e_core", "src", "t.txt"))
re2, _ = rpc(s_emb, {"id": "e2"})
assert re2["ok"] is False and len(re2["diagnostics"]) > 0, re2
# Repeat while still missing -> still returns error
re3, _ = rpc(s_emb, {"id": "e3"})
assert re3["ok"] is False and re3["diagnostics"] == re2["diagnostics"], (re2, re3)
# Compare with cold check
p_ecold = subprocess.run([pionc, "check", "--workspace", "--json"], cwd=emb_ws,
                         capture_output=True, text=True,
                         env=dict(os.environ, PION_CACHE_DIR=os.path.join(root, "cas_emb_cold")))
assert norm_diags(re2["diagnostics"], emb_ws) == norm_diags(json.loads(p_ecold.stdout)["diagnostics"], emb_ws)
# Restore t.txt -> ok again
write_file(os.path.join(emb_ws, "e_core", "src", "t.txt"), "hello again\n")
assert rpc(s_emb, {"id": "e4"})[0]["ok"] is True
rpc(s_emb, {"quit": True})
assert s_emb.wait(timeout=15) == 0

print("  whole-workspace check --server (cutoff, parity, dev-deps, types, reload, embed, security): OK")
PY

# 1e. Whole-workspace regression matrix: @pion-absent + errored-entry dep-gen invalidation,
#     test/target/subpkg overlay filtering, lazy dev-dependency loading, test-stage failure
#     propagation, directory-first source ordering, prebuilt validation, empty-CAS reload pin
#     cleanup, external path deps under include_types, on-disk baseline case collisions,
#     hybrid root vs pure virtual workspace boundary, and W_DUPLICATE_PACKAGE split warnings.
python3 -S - "$PIONC" "$TMP_DIR" <<'PY'
import json
import os
import re
import shutil
import subprocess
import sys

pionc = sys.argv[1]
root = os.path.abspath(os.path.join(sys.argv[2], "ws_server_r2"))
if os.path.exists(root):
    shutil.rmtree(root)
os.makedirs(root, exist_ok=True)


def wf(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def norm_obj(obj, d):
    s = json.dumps(obj, separators=(",", ":"))
    for prefix in (os.path.realpath(d), d):
        s = s.replace(prefix + "/", "<WS>/").replace(prefix, "<WS>")
    return s


def start_srv(ws_dir, cas_dir, extra=None, trace=False):
    env = dict(os.environ, PION_CACHE_DIR=cas_dir)
    if trace:
        env["PION_CHECK_SERVER_TRACE"] = "1"
    return subprocess.Popen(
        [pionc, "check", "--server"] + (extra or []) + [ws_dir],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        text=True, env=env,
    )


def parse_ws_traces(stderr_text):
    out = []
    for line in stderr_text.splitlines():
        if line.startswith("[check-server] ws-"):
            rec = {"raw": line}
            for k, v in re.findall(r"(\w+)=(\d+)", line):
                rec[k] = int(v)
            out.append(rec)
    return out


def rpc(proc, obj):
    proc.stdin.write(json.dumps(obj) + "\n")
    proc.stdin.flush()
    raw = proc.stdout.readline()
    assert raw, f"server exited early: {proc.stderr.read()}"
    return json.loads(raw)


def cold(ws_dir, cas_dir, include_tests=False):
    if os.path.exists(cas_dir):
        shutil.rmtree(cas_dir)
    cmd = [pionc, "check", "--workspace", "--json"]
    if include_tests:
        cmd.append("--include-tests")
    p = subprocess.run(cmd, cwd=ws_dir, capture_output=True, text=True,
                       env=dict(os.environ, PION_CACHE_DIR=cas_dir))
    doc = json.loads(p.stdout)
    return doc["ok"], norm_obj(doc["diagnostics"], ws_dir), doc.get("warnings", [])


def stop_srv(proc):
    rpc(proc, {"quit": True})
    assert proc.wait(timeout=15) == 0


# P0: @pion-absent revalidation + errored-entry dep-gen invalidation (both prod & test, cold & CAS-warmed).
for warm in (False, True):
    tag = "warm" if warm else "cold"
    p0_ws = os.path.join(root, f"p0_{tag}")
    p0_cas = os.path.join(root, f"cas_p0_{tag}")
    dep_clean = "pub fn pad1() -> Int { 1 }\n"
    dep_inh_1 = dep_clean + "fn m_inh() -> Int { 1 }\n"
    dep_inh_2 = dep_clean + "\n\nfn m_inh() -> Int { 1 }\n"
    dep_tst_1 = dep_clean + "fn m_test() -> Int { 1 }\n"
    dep_tst_2 = dep_clean + "\n\nfn m_test() -> Int { 1 }\n"

    wf(os.path.join(p0_ws, "pion.toml"), '[workspace]\nmembers = ["dep", "client"]\n')
    wf(os.path.join(p0_ws, "dep", "pion.toml"), '[package]\nname = "dep"\nversion = "0.1.0"\n')
    wf(os.path.join(p0_ws, "dep", "src", "lib.pion"), dep_clean)
    wf(os.path.join(p0_ws, "client", "pion.toml"),
       '[package]\nname = "client"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../dep" }\n')
    wf(os.path.join(p0_ws, "client", "src", "lib.pion"),
       'import "dep" as L1\npub struct L1 { n : Int }\npub fn L1::m_inh() -> Int { 7 }\n'
       'pub fn use_p() -> Int { L1::m_inh() + L1::pad1() }\n')
    wf(os.path.join(p0_ws, "client", "tests", "t_test.pion"),
       'import "dep" as LT\npub struct LT { n : Int }\npub fn LT::m_test() -> Int { 7 }\n'
       'test "t_abs" { debug_assert(LT::m_test() == 7, "ok") }\n')

    if warm:
        ok_w, _, _ = cold(p0_ws, p0_cas, include_tests=True)
        assert ok_w is True

    s0 = start_srv(p0_ws, p0_cas, trace=warm)
    assert rpc(s0, {"id": "a0"})["ok"] is True
    assert rpc(s0, {"id": "a1", "include_tests": True})["ok"] is True

    # Prod: clean -> add private fn -> move down 2 lines (updates fix-it line!) -> remove recovers
    for label, src, want_ok in [
        ("inh1", dep_inh_1, False),
        ("inh2", dep_inh_2, False),
        ("inh_clean", dep_clean, True),
    ]:
        r = rpc(s0, {"id": label, "files": {"dep/src/lib.pion": src}})
        assert r["ok"] is want_ok, (tag, label, r)
        if not want_ok:
            assert any(d["code"] == "E_PRIVATE_SYMBOL" for d in r["diagnostics"]), (tag, label, r)
        cw = os.path.join(root, f"p0_cw_{tag}_{label}")
        shutil.copytree(p0_ws, cw)
        wf(os.path.join(cw, "dep", "src", "lib.pion"), src)
        cok, cdiags, _ = cold(cw, os.path.join(root, f"cas_cw_{tag}_{label}"))
        assert (r["ok"], norm_obj(r["diagnostics"], p0_ws)) == (cok, cdiags), (tag, label, r["diagnostics"], cdiags)
        shutil.rmtree(cw)

    # Test: clean -> add private fn -> move down 2 lines -> remove recovers
    for label, src, want_ok in [
        ("tst1", dep_tst_1, False),
        ("tst2", dep_tst_2, False),
        ("tst_clean", dep_clean, True),
    ]:
        r = rpc(s0, {"id": label, "include_tests": True, "files": {"dep/src/lib.pion": src}})
        assert r["ok"] is want_ok, (tag, label, r)
        if not want_ok:
            assert any(d["code"] == "E_PRIVATE_SYMBOL" for d in r["diagnostics"]), (tag, label, r)
        cw = os.path.join(root, f"p0_cw_{tag}_{label}")
        shutil.copytree(p0_ws, cw)
        wf(os.path.join(cw, "dep", "src", "lib.pion"), src)
        cok, cdiags, _ = cold(cw, os.path.join(root, f"cas_cw_{tag}_{label}"), include_tests=True)
        assert (r["ok"], norm_obj(r["diagnostics"], p0_ws)) == (cok, cdiags), (tag, label, r["diagnostics"], cdiags)
        shutil.rmtree(cw)

    stop_srv(s0)
    if warm:
        p0_traces = parse_ws_traces(s0.stderr.read())
        assert len(p0_traces) >= 2, p0_traces
        assert p0_traces[0]["checked_pkgs"] == 0 and p0_traces[0]["parse_calls"] == 0, p0_traces[0]
print("  P0 @pion-absent & errored dep-gen invalidation (prod+test, cold+CAS): OK")

# P1-1: test overlay misclassification, [targets] filtering, and nested subpackage pion.toml.
p1_ws = os.path.join(root, "p1_cls")
wf(os.path.join(p1_ws, "pion.toml"), '[workspace]\nmembers = ["p1"]\n')
wf(os.path.join(p1_ws, "p1", "pion.toml"),
   '[package]\nname = "p1"\nversion = "0.1.0"\n\n[targets]\n"src/lib.pion" = ["native"]\n"src/other_os.pion" = ["wasm32"]\n')
wf(os.path.join(p1_ws, "p1", "src", "lib.pion"), "pub fn ok_fn() -> Int { 1 }\n")
wf(os.path.join(p1_ws, "p1", "src", "other_os.pion"), "pub fn wasm_only() -> Int { 1 }\n")
wf(os.path.join(p1_ws, "p1", "src", "plain_file"), "not a directory\n")
wf(os.path.join(p1_ws, "p1", "src", "sub", "pion.toml"), '[package]\nname = "sub"\nversion = "0.1.0"\n')
wf(os.path.join(p1_ws, "p1", "src", "sub", "bad.pion"), 'pub fn bad() -> Int { "no" }\n')

s1 = start_srv(p1_ws, os.path.join(root, "cas_p1"))
assert rpc(s1, {"id": "p1_0"})["ok"] is True
r_p1_off = rpc(s1, {
    "id": "p1_off",
    "include_tests": False,
    "files": {
        "p1/tests/extra_test.pion": 'test "bad" { let x : Int = "oops" }\n',
        "p1/src/extra_test.pion": 'test "bad2" { let y : Int = "oops" }\n',
        "p1/src/other_os.pion": 'pub fn wrong_target() -> Int { "oops" }\n',
        "p1/src/plain_file/bad.pion": 'pub fn file_prefix_bad() -> Int { "oops" }\n',
        "p1/src/sub/bad.pion": 'pub fn sub_bad() -> Int { "oops" }\n',
    },
})
assert r_p1_off["ok"] is True, r_p1_off
r_p1_on_ign = rpc(s1, {
    "id": "p1_on_ign",
    "include_tests": True,
    "files": {
        "p1/src/other_os.pion": 'pub fn wrong_target() -> Int { "oops" }\n',
        "p1/src/sub/bad.pion": 'pub fn sub_bad() -> Int { "oops" }\n',
    },
})
assert r_p1_on_ign["ok"] is True, r_p1_on_ign
r_p1_on_tst = rpc(s1, {
    "id": "p1_on_tst",
    "include_tests": True,
    "files": {"p1/tests/extra_test.pion": 'test "bad" { let x : Int = "oops" }\n'},
})
assert r_p1_on_tst["ok"] is False and len(r_p1_on_tst["diagnostics"]) > 0, r_p1_on_tst
# P2-2: `removed` on inactive `[targets]` file is rejected; active `[targets]` file removal/omission works.
r_p1_rem_inact = rpc(s1, {"id": "p1_rem_inact", "removed": ["p1/src/other_os.pion"]})
assert r_p1_rem_inact["ok"] is False and "protocol_error" in r_p1_rem_inact, r_p1_rem_inact
assert rpc(s1, {"id": "p1_rem_act", "removed": ["p1/src/lib.pion"]})["ok"] is True
assert rpc(s1, {"id": "p1_fr_omit", "full_replace": True, "files": {"p1/src/alt.pion": "pub fn alt() -> Int { 2 }\n"}})["ok"] is True
stop_srv(s1)
print("  P1-1 test/target/subpackage overlay classification: OK")

# P1-2: mode-0 production load isolates broken [dev-dependencies] to include_tests: true.
p2_ws = os.path.join(root, "p1_devbroken")
wf(os.path.join(p2_ws, "pion.toml"), '[workspace]\nmembers = ["m_app"]\n')
wf(os.path.join(p2_ws, "m_app", "pion.toml"),
   '[package]\nname = "m_app"\nversion = "0.1.0"\n\n[dev-dependencies]\nmissing_dev = { path = "../does_not_exist" }\n')
wf(os.path.join(p2_ws, "m_app", "src", "lib.pion"), "pub fn m() -> Int { 42 }\n")
s2 = start_srv(p2_ws, os.path.join(root, "cas_p2"))
assert rpc(s2, {"id": "p2_0"})["ok"] is True
assert rpc(s2, {"id": "p2_rel", "reload": True})["ok"] is True
r_p2_t = rpc(s2, {"id": "p2_t", "include_tests": True})
assert r_p2_t["ok"] is False and "protocol_error" in r_p2_t, r_p2_t
assert rpc(s2, {"id": "p2_after"})["ok"] is True
stop_srv(s2)
print("  P1-2 lazy mode-2 test graph (broken dev-deps don't block prod): OK")

# P1-3: test-stage failure propagation (upstream test error skips downstream test).
p3_ws = os.path.join(root, "p1_tprop")
u_bad_t = 'test "u_bad" { let x : Int = "bad" }\n'
u_ok_t = 'test "u_ok" { debug_assert(u_fn() == 1, "u") }\n'
d_bad_t = 'test "d_bad" { let y : Int = "bad" }\n'
wf(os.path.join(p3_ws, "pion.toml"), '[workspace]\nmembers = ["u", "d"]\n')
wf(os.path.join(p3_ws, "u", "pion.toml"), '[package]\nname = "u"\nversion = "0.1.0"\n')
wf(os.path.join(p3_ws, "u", "src", "lib.pion"), "pub fn u_fn() -> Int { 1 }\n")
wf(os.path.join(p3_ws, "u", "tests", "u_test.pion"), u_bad_t)
wf(os.path.join(p3_ws, "d", "pion.toml"),
   '[package]\nname = "d"\nversion = "0.1.0"\n\n[dependencies]\nu = { path = "../u" }\n')
wf(os.path.join(p3_ws, "d", "src", "lib.pion"), 'import "u" as u\npub fn d_fn() -> Int { u::u_fn() }\n')
wf(os.path.join(p3_ws, "d", "tests", "d_test.pion"), d_bad_t)
s3 = start_srv(p3_ws, os.path.join(root, "cas_p3"))
assert rpc(s3, {"id": "p3_prod"})["ok"] is True
c3_ok, c3_diags, _ = cold(p3_ws, os.path.join(root, "cas_p3_cold"), include_tests=True)
r_p3_miss = rpc(s3, {"id": "p3_miss", "include_tests": True})
r_p3_hit = rpc(s3, {"id": "p3_hit", "include_tests": True})
assert r_p3_miss["ok"] is False and (r_p3_miss["ok"], norm_obj(r_p3_miss["diagnostics"], p3_ws)) == (c3_ok, c3_diags), (r_p3_miss, c3_diags)
assert (r_p3_hit["ok"], norm_obj(r_p3_hit["diagnostics"], p3_ws)) == (c3_ok, c3_diags), (r_p3_hit, c3_diags)
assert not any("d_test.pion" in d.get("file", "") for d in r_p3_miss["diagnostics"]), r_p3_miss
# Trigger test cache hit path explicitly and compare full diagnostics with cold CLI.
r_p3_alt = rpc(s3, {"id": "p3_alt", "include_tests": True, "files": {"d/tests/d_test.pion": d_bad_t + "\n"}})
assert (r_p3_alt["ok"], norm_obj(r_p3_alt["diagnostics"], p3_ws)) == (c3_ok, c3_diags), (r_p3_alt, c3_diags)
# Fix upstream test -> downstream test error now surfaces (and matches cold CLI).
c3_fix_ws = os.path.join(root, "p1_tprop_fix")
shutil.copytree(p3_ws, c3_fix_ws)
wf(os.path.join(c3_fix_ws, "u", "tests", "u_test.pion"), u_ok_t)
c3f_ok, c3f_diags, _ = cold(c3_fix_ws, os.path.join(root, "cas_p3f_cold"), include_tests=True)
r_p3_fix = rpc(s3, {"id": "p3_fix", "include_tests": True, "files": {"u/tests/u_test.pion": u_ok_t}})
assert r_p3_fix["ok"] is False and (r_p3_fix["ok"], norm_obj(r_p3_fix["diagnostics"], p3_ws)) == (c3f_ok, c3f_diags), (r_p3_fix, c3f_diags)
assert any("d_test.pion" in d.get("file", "") for d in r_p3_fix["diagnostics"]), r_p3_fix
shutil.rmtree(c3_fix_ws)
stop_srv(s3)
print("  P1-3 test-stage failure propagation (miss & hit paths): OK")

# P1-4: directory-first recursive file order (`src/z.pion` precedes `src/a/b.pion`).
p4_ws = os.path.join(root, "p1_order")
wf(os.path.join(p4_ws, "pion.toml"), '[workspace]\nmembers = ["ord"]\n')
wf(os.path.join(p4_ws, "ord", "pion.toml"), '[package]\nname = "ord"\nversion = "0.1.0"\n')
wf(os.path.join(p4_ws, "ord", "src", "z.pion"), "pub struct S { x : Int }\n")
wf(os.path.join(p4_ws, "ord", "src", "a", "b.pion"), "pub struct S { y : Int }\n")
c4_ok, c4_diags, _ = cold(p4_ws, os.path.join(root, "cas_p4_cold"))
s4 = start_srv(p4_ws, os.path.join(root, "cas_p4"))
r_p4 = rpc(s4, {"id": "p4_0"})
assert r_p4["ok"] is False and (r_p4["ok"], norm_obj(r_p4["diagnostics"], p4_ws)) == (c4_ok, c4_diags), (r_p4, c4_diags)
assert any(d["code"] == "E_DUP_DEF" and d.get("file", "").endswith("src/a/b.pion") for d in r_p4["diagnostics"]), r_p4
stop_srv(s4)
print("  P1-4 directory-first recursive source order (`src/z.pion` before `src/a/b.pion`): OK")

# P1-5: drv_prebuilt_checked on startup & atomic reload.
p5_ws = os.path.join(root, "p1_prebuilt")
wf(os.path.join(p5_ws, "pion.toml"), '[workspace]\nmembers = ["app"]\n')
wf(os.path.join(p5_ws, "app", "pion.toml"), '[package]\nname = "app"\nversion = "0.1.0"\n')
wf(os.path.join(p5_ws, "app", "src", "lib.pion"), "pub fn ok() -> Int { 1 }\n")
s5 = start_srv(p5_ws, os.path.join(root, "cas_p5"))
assert rpc(s5, {"id": "p5_0"})["ok"] is True
wf(os.path.join(p5_ws, "app", "pion.toml"),
   '[package]\nname = "app"\nversion = "0.1.0"\n\n[link.dep.zll]\nprebuilt = "stat"\n')
r_p5_rel = rpc(s5, {"id": "p5_rel", "reload": True})
assert r_p5_rel["ok"] is False and "E_PREBUILT_SELECT" in r_p5_rel.get("protocol_error", ""), r_p5_rel
assert rpc(s5, {"id": "p5_keep"})["ok"] is True
stop_srv(s5)
p5_start = subprocess.run([pionc, "check", "--server", p5_ws], stdin=subprocess.DEVNULL,
                          capture_output=True, text=True,
                          env=dict(os.environ, PION_CACHE_DIR=os.path.join(root, "cas_p5_s")))
assert p5_start.returncode != 0 and "E_PREBUILT_SELECT" in p5_start.stderr, (p5_start.returncode, p5_start.stderr)
print("  P1-5 drv_prebuilt_checked on startup and atomic reload: OK")

# P1-6: empty CAS + repeated reload must not leak `.pin.lock` fds.
p6_ws = os.path.join(root, "p1_pinleak")
p6_cas = os.path.join(root, "cas_p6_empty")
wf(os.path.join(p6_ws, "pion.toml"), '[workspace]\nmembers = ["a"]\n')
wf(os.path.join(p6_ws, "a", "pion.toml"), '[package]\nname = "a"\nversion = "0.1.0"\n')
wf(os.path.join(p6_ws, "a", "src", "lib.pion"), "pub fn a() -> Int { 1 }\n")
s6 = start_srv(p6_ws, p6_cas)
for ri in range(4):
    assert rpc(s6, {"id": f"r{ri}", "reload": True})["ok"] is True
fd_dir = f"/proc/{s6.pid}/fd"
if os.path.isdir(fd_dir):
    leaked = []
    for name in os.listdir(fd_dir):
        try:
            tgt = os.readlink(os.path.join(fd_dir, name))
            if ".pin.lock" in tgt:
                leaked.append(tgt)
        except OSError:
            pass
    assert leaked == [], f"leaked .pin.lock fds: {leaked}"
stop_srv(s6)
print("  P1-6 empty-CAS repeated reload closes .pin.lock fd: OK")

# P1-7: two external path deps outside workspace root don't collide in include_types.
p7_ext1 = os.path.join(root, "ext1")
p7_ext2 = os.path.join(root, "ext2")
p7_ws = os.path.join(root, "p1_extws")
wf(os.path.join(p7_ext1, "pion.toml"), '[package]\nname = "ext1"\nversion = "0.1.0"\n')
wf(os.path.join(p7_ext1, "src", "lib.pion"), "pub fn e1() -> Int { 1 }\n")
wf(os.path.join(p7_ext2, "pion.toml"), '[package]\nname = "ext2"\nversion = "0.1.0"\n')
wf(os.path.join(p7_ext2, "src", "lib.pion"), "pub fn e2() -> Int { 2 }\n")
wf(os.path.join(p7_ws, "pion.toml"), '[workspace]\nmembers = ["app"]\n')
wf(os.path.join(p7_ws, "app", "pion.toml"),
   '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\next1 = { path = "../../ext1" }\next2 = { path = "../../ext2" }\n')
wf(os.path.join(p7_ws, "app", "src", "main.pion"),
   'import "ext1" as e1\nimport "ext2" as e2\nfn main() -> Int { e1::e1() + e2::e2() }\n')
s7 = start_srv(p7_ws, os.path.join(root, "cas_p7"))
r_p7 = rpc(s7, {"id": "p7_ty", "include_types": True})
assert r_p7["ok"] is True and [f["file"] for f in r_p7["types"]] == ["app/src/main.pion"], r_p7
wf(os.path.join(p7_ext1, "src", "lib.pion"), 'pub fn e1() -> Int { "bad" }\n')
assert rpc(s7, {"id": "p7_rel", "reload": True})["ok"] is True
r_p7_err = rpc(s7, {"id": "p7_err", "include_types": True})
assert r_p7_err["ok"] is False and any("ext1" in d.get("file", "") for d in r_p7_err["diagnostics"]), r_p7_err
assert [f["file"] for f in r_p7_err["types"]] == ["app/src/main.pion"], r_p7_err
stop_srv(s7)
print("  P1-7 external path deps excluded from include_types while still checked: OK")

# P1-8 + R3 P1-5 + R4 P1-1: single-file overlay collision runs unconditionally on all volumes;
# two-file on-disk collision runs when the volume is case-sensitive.
probe_dir = os.path.join(root, "case_probe")
os.makedirs(probe_dir, exist_ok=True)
wf(os.path.join(probe_dir, "A.txt"), "1")
wf(os.path.join(probe_dir, "a.txt"), "2")
is_case_sensitive = open(os.path.join(probe_dir, "A.txt")).read() == "1"

p8_one = os.path.join(root, "p1_case_one")
wf(os.path.join(p8_one, "pion.toml"), '[workspace]\nmembers = ["ci"]\n')
wf(os.path.join(p8_one, "ci", "pion.toml"), '[package]\nname = "ci"\nversion = "0.1.0"\n')
wf(os.path.join(p8_one, "ci", "src", "A.pion"), "pub fn a() -> Int { 1 }\n")
s8o = start_srv(p8_one, os.path.join(root, "cas_p8_one"))
r_p8o_bad = rpc(s8o, {"id": "p8o_bad", "files": {"ci/src/a.pion": "pub fn b() -> Int { 2 }\n"}})
assert r_p8o_bad["ok"] is False and "case-insensitive path collision" in r_p8o_bad.get("protocol_error", ""), r_p8o_bad
# Same-frame `removed` + `files` with colliding spellings must fail with protocol_error (SPEC §5.7).
r_p8o_both = rpc(s8o, {"id": "p8o_both", "removed": ["ci/src/A.pion"], "files": {"ci/src/a.pion": "pub fn b() -> Int { 2 }\n"}})
assert r_p8o_both["ok"] is False and "protocol_error" in r_p8o_both, r_p8o_both
assert rpc(s8o, {"id": "p8o_rem", "removed": ["ci/src/A.pion"]})["ok"] is True
assert rpc(s8o, {"id": "p8o_fr", "full_replace": True, "files": {"ci/src/a.pion": "pub fn b() -> Int { 2 }\n"}})["ok"] is True
stop_srv(s8o)

if is_case_sensitive:
    p8_ws = os.path.join(root, "p1_case")
    wf(os.path.join(p8_ws, "pion.toml"), '[workspace]\nmembers = ["ci"]\n')
    wf(os.path.join(p8_ws, "ci", "pion.toml"), '[package]\nname = "ci"\nversion = "0.1.0"\n')
    wf(os.path.join(p8_ws, "ci", "src", "A.pion"), "pub fn a() -> Int { 1 }\n")
    wf(os.path.join(p8_ws, "ci", "src", "a.pion"), "pub fn b() -> Int { 2 }\n")
    s8 = start_srv(p8_ws, os.path.join(root, "cas_p8"))
    r_p8_bad = rpc(s8, {"id": "p8_bad"})
    assert r_p8_bad["ok"] is False and "case-insensitive path collision" in r_p8_bad.get("protocol_error", ""), r_p8_bad
    assert rpc(s8, {"id": "p8_rem", "removed": ["ci/src/A.pion"]})["ok"] is True
    assert rpc(s8, {"id": "p8_fr", "full_replace": True, "files": {"ci/src/a.pion": "pub fn b() -> Int { 2 }\n"}})["ok"] is True
    stop_srv(s8)
print(f"  P1-8 case-insensitive collision (case_sensitive={is_case_sensitive}): OK")

# P2-1: hybrid [package]+[workspace] root keeps single-package mode; virtual workspace covers non-default-members.
p9_hyb = os.path.join(root, "p2_hybrid")
wf(os.path.join(p9_hyb, "pion.toml"),
   '[package]\nname = "hroot"\nversion = "0.1.0"\n\n[workspace]\nmembers = ["m1"]\n')
wf(os.path.join(p9_hyb, "src", "main.pion"), "fn main() -> Int { 0 }\n")
wf(os.path.join(p9_hyb, "m1", "pion.toml"), '[package]\nname = "m1"\nversion = "0.1.0"\n')
wf(os.path.join(p9_hyb, "m1", "src", "lib.pion"), 'pub fn m() -> Int { "bad" }\n')
s9h = start_srv(p9_hyb, os.path.join(root, "cas_p9h"))
r_p9h = rpc(s9h, {"id": "h0", "include_types": True})
assert r_p9h["ok"] is True and [f["file"] for f in r_p9h["types"]] == ["src/main.pion"], r_p9h
stop_srv(s9h)

p9_dm = os.path.join(root, "p2_defmem")
wf(os.path.join(p9_dm, "pion.toml"),
   '[workspace]\nmembers = ["a", "b"]\ndefault-members = ["a"]\n')
wf(os.path.join(p9_dm, "a", "pion.toml"), '[package]\nname = "a"\nversion = "0.1.0"\n')
wf(os.path.join(p9_dm, "a", "src", "lib.pion"), "pub fn a() -> Int { 1 }\n")
wf(os.path.join(p9_dm, "b", "pion.toml"), '[package]\nname = "b"\nversion = "0.1.0"\n')
wf(os.path.join(p9_dm, "b", "src", "lib.pion"), 'pub fn b() -> Int { "bad" }\n')
c9_ok, c9_diags, _ = cold(p9_dm, os.path.join(root, "cas_p9dm_cold"))
s9d = start_srv(p9_dm, os.path.join(root, "cas_p9dm"))
r_p9d = rpc(s9d, {"id": "dm0"})
assert r_p9d["ok"] is False and (r_p9d["ok"], norm_obj(r_p9d["diagnostics"], p9_dm)) == (c9_ok, c9_diags), (r_p9d, c9_diags)
stop_srv(s9d)
print("  P2-1 hybrid root boundary & default-members parity with --workspace: OK")

# P2-2: W_DUPLICATE_PACKAGE split between prod and test views.
p10_ws = os.path.join(root, "p2_dupwarn")
wf(os.path.join(p10_ws, "pion.toml"), '[workspace]\nmembers = ["app"]\n')
wf(os.path.join(p10_ws, "v1", "pion.toml"), '[package]\nname = "dup"\nversion = "0.1.0"\n')
wf(os.path.join(p10_ws, "v1", "src", "lib.pion"), "pub fn v() -> Int { 1 }\n")
wf(os.path.join(p10_ws, "v2", "pion.toml"), '[package]\nname = "dup"\nversion = "0.2.0"\n')
wf(os.path.join(p10_ws, "v2", "src", "lib.pion"), "pub fn v() -> Int { 2 }\n")
wf(os.path.join(p10_ws, "sub", "pion.toml"),
   '[package]\nname = "sub"\nversion = "0.1.0"\n\n[dependencies]\ndup = { path = "../v2" }\n')
wf(os.path.join(p10_ws, "sub", "src", "lib.pion"), 'import "dup" as d\npub fn s() -> Int { d::v() }\n')
wf(os.path.join(p10_ws, "helper", "pion.toml"),
   '[package]\nname = "helper"\nversion = "0.1.0"\n\n[dependencies]\ndup = { path = "../v1" }\nsub = { path = "../sub" }\n')
wf(os.path.join(p10_ws, "helper", "src", "lib.pion"),
   'import "dup" as d\nimport "sub" as s\npub fn h() -> Int { d::v() + s::s() }\n')
wf(os.path.join(p10_ws, "app", "pion.toml"),
   '[package]\nname = "app"\nversion = "0.1.0"\n\n[dev-dependencies]\nhelper = { path = "../helper" }\n')
wf(os.path.join(p10_ws, "app", "src", "lib.pion"), "pub fn a() -> Int { 1 }\n")
wf(os.path.join(p10_ws, "app", "tests", "a_test.pion"),
   'import "helper" as h\ntest "ok" { debug_assert(a() + h::h() == 4, "ok") }\n')
_, _, c10_pw = cold(p10_ws, os.path.join(root, "cas_p10_pw"), include_tests=False)
_, _, c10_tw = cold(p10_ws, os.path.join(root, "cas_p10_tw"), include_tests=True)
assert not any(w.get("code") == "W_DUPLICATE_PACKAGE" for w in c10_pw), c10_pw
assert any(w.get("code") == "W_DUPLICATE_PACKAGE" for w in c10_tw), c10_tw
s10 = start_srv(p10_ws, os.path.join(root, "cas_p10"))
r_p10_p = rpc(s10, {"id": "p10_p"})
r_p10_t = rpc(s10, {"id": "p10_t", "include_tests": True})
assert r_p10_p["ok"] is True and not any(w.get("code") == "W_DUPLICATE_PACKAGE" for w in r_p10_p.get("warnings", [])), r_p10_p
assert r_p10_t["ok"] is True and any(w.get("code") == "W_DUPLICATE_PACKAGE" for w in r_p10_t.get("warnings", [])), r_p10_t
assert r_p10_p.get("warnings", []) == c10_pw, (r_p10_p.get("warnings"), c10_pw)
assert r_p10_t.get("warnings", []) == c10_tw, (r_p10_t.get("warnings"), c10_tw)
stop_srv(s10)
print("  P2-2 W_DUPLICATE_PACKAGE prod/test warning split: OK")

# R3 P1-1: lazy mode-2 test graph must not drift from published prod snapshot or bypass mode check.
r3_p1 = os.path.join(root, "r3_p1_drift")
wf(os.path.join(r3_p1, "pion.toml"), '[workspace]\nmembers = ["m"]\n')
wf(os.path.join(r3_p1, "m", "pion.toml"), '[package]\nname = "m"\nversion = "0.1.0"\n')
wf(os.path.join(r3_p1, "m", "src", "lib.pion"), 'pub fn f() -> Int { "bad" }\n')
sr3_1 = start_srv(r3_p1, os.path.join(root, "cas_r3_p1"))
r_d0 = rpc(sr3_1, {"id": "d0"})
assert r_d0["ok"] is False, r_d0
# Edit prod source on disk without reload -> include_tests: true refuses drift, `{}` stays consistent.
wf(os.path.join(r3_p1, "m", "src", "lib.pion"), "pub fn f() -> Int { 1 }\n")
r_d1 = rpc(sr3_1, {"id": "d1", "include_tests": True})
assert r_d1["ok"] is False and "reload" in r_d1.get("protocol_error", ""), r_d1
r_d2 = rpc(sr3_1, {"id": "d2"})
assert r_d2["ok"] is False and r_d2["diagnostics"] == r_d0["diagnostics"], (r_d2, r_d0)
# Reload picks up fix cleanly, then both views succeed.
assert rpc(sr3_1, {"id": "d_rel", "reload": True})["ok"] is True
assert rpc(sr3_1, {"id": "d_ok_p"})["ok"] is True
assert rpc(sr3_1, {"id": "d_ok_t", "include_tests": True})["ok"] is True
stop_srv(sr3_1)

r3_p1m = os.path.join(root, "r3_p1_mode")
wf(os.path.join(r3_p1m, "pion.toml"), '[workspace]\nmembers = ["m"]\n')
wf(os.path.join(r3_p1m, "m", "pion.toml"), '[package]\nname = "m"\nversion = "0.1.0"\n')
wf(os.path.join(r3_p1m, "m", "src", "lib.pion"), "pub fn f() -> Int { 1 }\n")
sr3_1m = start_srv(r3_p1m, os.path.join(root, "cas_r3_p1m"))
assert rpc(sr3_1m, {"id": "m0"})["ok"] is True
wf(os.path.join(r3_p1m, "pion.toml"), '[package]\nname = "single"\nversion = "0.1.0"\n')
r_m_rel = rpc(sr3_1m, {"id": "m_rel", "reload": True})
assert r_m_rel["ok"] is False and "protocol_error" in r_m_rel, r_m_rel
r_m_t = rpc(sr3_1m, {"id": "m_t", "include_tests": True})
assert r_m_t["ok"] is False and "reload" in r_m_t.get("protocol_error", ""), r_m_t
assert rpc(sr3_1m, {"id": "m_after"})["ok"] is True
stop_srv(sr3_1m)
print("  R3 P1-1 lazy test graph rejects prod drift & failed-reload mode change: OK")

# R3 P1-2: subpackage boundary is frozen at snapshot load time (no live disk read).
r3_p2 = os.path.join(root, "r3_p2_subpkg")
wf(os.path.join(r3_p2, "pion.toml"), '[workspace]\nmembers = ["p"]\n')
wf(os.path.join(r3_p2, "p", "pion.toml"), '[package]\nname = "p"\nversion = "0.1.0"\n')
wf(os.path.join(r3_p2, "p", "src", "lib.pion"), "pub fn p() -> Int { 1 }\n")
wf(os.path.join(r3_p2, "p", "src", "g", "f.pion"), "pub fn g() -> Int { 2 }\n")
sr3_2 = start_srv(r3_p2, os.path.join(root, "cas_r3_p2"))
bad_ov = {"p/src/g/f.pion": 'pub fn g() -> Int { "bad" }\n'}
r_s0 = rpc(sr3_2, {"id": "s0", "files": bad_ov})
assert r_s0["ok"] is False, r_s0
# Add `p/src/g/pion.toml` on disk without reload -> both check and include_types stay consistent.
wf(os.path.join(r3_p2, "p", "src", "g", "pion.toml"), '[package]\nname = "g"\nversion = "0.1.0"\n')
r_s1 = rpc(sr3_2, {"id": "s1", "files": bad_ov})
r_s2 = rpc(sr3_2, {"id": "s2", "include_types": True, "files": bad_ov})
assert r_s1["ok"] is False and r_s2["ok"] is False, (r_s1, r_s2)
assert r_s1["diagnostics"] == r_s2["diagnostics"], (r_s1, r_s2)
# After reload, `p/src/g/` is frozen as a subpackage and ignored.
assert rpc(sr3_2, {"id": "s_rel", "reload": True})["ok"] is True
assert rpc(sr3_2, {"id": "s3", "files": bad_ov})["ok"] is True
assert rpc(sr3_2, {"id": "s4", "include_types": True, "files": bad_ov})["ok"] is True
stop_srv(sr3_2)
print("  R3 P1-2 frozen subpackage boundary across check/include_types/reload: OK")

# R3 P1-3: unreadable test file emits per-package E_INTERNAL_STUB (skipped if prod failed).
if hasattr(os, "geteuid") and os.geteuid() != 0:
    r3_p3 = os.path.join(root, "r3_p3_unreadable")
    wf(os.path.join(r3_p3, "pion.toml"), '[workspace]\nmembers = ["a", "b"]\n')
    wf(os.path.join(r3_p3, "a", "pion.toml"), '[package]\nname = "a"\nversion = "0.1.0"\n')
    wf(os.path.join(r3_p3, "a", "src", "lib.pion"), "pub fn a() -> Int { 1 }\n")
    unr = os.path.join(r3_p3, "a", "src", "a_test.pion")
    wf(unr, 'test "a" { debug_assert(a() == 1, "a") }\n')
    wf(os.path.join(r3_p3, "b", "pion.toml"), '[package]\nname = "b"\nversion = "0.1.0"\n')
    wf(os.path.join(r3_p3, "b", "src", "lib.pion"), 'pub fn b() -> Int { "bad" }\n')
    os.chmod(unr, 0)
    try:
        c_uok, c_udiags, _ = cold(r3_p3, os.path.join(root, "cas_r3_p3_cold"), include_tests=True)
        sr3_3 = start_srv(r3_p3, os.path.join(root, "cas_r3_p3"))
        r_u = rpc(sr3_3, {"id": "u0", "include_tests": True})
        assert "protocol_error" not in r_u, r_u
        assert r_u["ok"] is False and (r_u["ok"], norm_obj(r_u["diagnostics"], r3_p3)) == (c_uok, c_udiags), (r_u, c_udiags)
        assert any(d["code"] == "E_INTERNAL_STUB" for d in r_u["diagnostics"]), r_u
        assert any("b/src/lib.pion" in d.get("file", "") for d in r_u["diagnostics"]), r_u
        # If `a`'s prod fails via overlay, `a`'s unreadable test read error is skipped (matches cold CLI).
        r_u_ap = rpc(sr3_3, {"id": "u1", "include_tests": True, "files": {"a/src/lib.pion": 'pub fn a() -> Int { "bad" }\n'}})
        assert "protocol_error" not in r_u_ap and not any(d["code"] == "E_INTERNAL_STUB" for d in r_u_ap["diagnostics"]), r_u_ap
        # R4 P1-2: overlaying, removing, or full-replacing the unreadable test clears `E_INTERNAL_STUB`.
        r_u_ov = rpc(sr3_3, {"id": "u_ov", "include_tests": True, "files": {"a/src/a_test.pion": 'test "a" { debug_assert(a() == 1, "ok") }\n'}})
        assert "protocol_error" not in r_u_ov and not any(d["code"] == "E_INTERNAL_STUB" for d in r_u_ov["diagnostics"]), r_u_ov
        r_u_rm = rpc(sr3_3, {"id": "u_rm", "include_tests": True, "removed": ["a/src/a_test.pion"]})
        assert "protocol_error" not in r_u_rm and not any(d["code"] == "E_INTERNAL_STUB" for d in r_u_rm["diagnostics"]), r_u_rm
        r_u_fr = rpc(sr3_3, {"id": "u_fr", "include_tests": True, "full_replace": True, "files": {"a/src/lib.pion": "pub fn a() -> Int { 1 }\n"}})
        assert r_u_fr["ok"] is True, r_u_fr
        stop_srv(sr3_3)
    finally:
        os.chmod(unr, 0o600)
    # R4 P1-2: non-editable external path dep (`editable=false, test_local=true`) keeps its
    # unreadable test error even on `full_replace: true` (matches cold CLI).
    r4_ext = os.path.join(root, "r4_ext1_unreadable")
    r4_ws = os.path.join(root, "r4_ext1_ws")
    wf(os.path.join(r4_ext, "pion.toml"), '[package]\nname = "ext1"\nversion = "0.1.0"\n')
    wf(os.path.join(r4_ext, "src", "lib.pion"), "pub fn e() -> Int { 1 }\n")
    ext_unr = os.path.join(r4_ext, "src", "ext1_test.pion")
    wf(ext_unr, 'test "e" { debug_assert(e() == 1, "ok") }\n')
    wf(os.path.join(r4_ws, "pion.toml"), '[workspace]\nmembers = ["app"]\n')
    wf(os.path.join(r4_ws, "app", "pion.toml"),
       '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\next1 = { path = "../../r4_ext1_unreadable" }\n')
    wf(os.path.join(r4_ws, "app", "src", "lib.pion"), 'import "ext1" as e\npub fn a() -> Int { e::e() }\n')
    os.chmod(ext_unr, 0)
    try:
        c_eok, c_ediags, _ = cold(r4_ws, os.path.join(root, "cas_r4_ext_cold"), include_tests=True)
        sr4_e = start_srv(r4_ws, os.path.join(root, "cas_r4_ext"))
        r_e0 = rpc(sr4_e, {"id": "e0", "include_tests": True})
        r_e1 = rpc(sr4_e, {"id": "e1", "include_tests": True, "full_replace": True, "files": {"app/src/lib.pion": 'import "ext1" as e\npub fn a() -> Int { e::e() }\n'}})
        c_ediags_n = c_ediags.replace(os.path.realpath(r4_ext), "<EXT>").replace(r4_ext, "<EXT>")
        r_e0_n = norm_obj(r_e0["diagnostics"], r4_ws).replace(os.path.realpath(r4_ext), "<EXT>").replace(r4_ext, "<EXT>")
        r_e1_n = norm_obj(r_e1["diagnostics"], r4_ws).replace(os.path.realpath(r4_ext), "<EXT>").replace(r4_ext, "<EXT>")
        assert (r_e0["ok"], r_e0_n) == (c_eok, c_ediags_n), (r_e0, c_ediags)
        assert (r_e1["ok"], r_e1_n) == (c_eok, c_ediags_n), (r_e1, c_ediags)
        assert any(d["code"] == "E_INTERNAL_STUB" for d in r_e1["diagnostics"]), r_e1
        stop_srv(sr4_e)
    finally:
        os.chmod(ext_unr, 0o600)
    print("  R3 P1-3 unreadable test source emits per-package E_INTERNAL_STUB (incl. ext1 full_replace): OK")

# R3 P1-4: cross-table case-insensitive collision (`x_TEST.pion` prod vs `x_test.pion` test).
r3_p4 = os.path.join(root, "r3_p4_cross_case")
wf(os.path.join(r3_p4, "pion.toml"), '[workspace]\nmembers = ["xc"]\n')
wf(os.path.join(r3_p4, "xc", "pion.toml"), '[package]\nname = "xc"\nversion = "0.1.0"\n')
wf(os.path.join(r3_p4, "xc", "src", "x_TEST.pion"), "pub fn x() -> Int { 1 }\n")
if is_case_sensitive:
    wf(os.path.join(r3_p4, "xc", "src", "x_test.pion"), 'test "x" { debug_assert(x() == 1, "ok") }\n')
    sr3_4 = start_srv(r3_p4, os.path.join(root, "cas_r3_p4_cs"))
    assert rpc(sr3_4, {"id": "xc_off", "include_tests": False})["ok"] is True
    r_xc_on = rpc(sr3_4, {"id": "xc_on", "include_tests": True})
    assert r_xc_on["ok"] is False and "case-insensitive path collision" in r_xc_on.get("protocol_error", ""), r_xc_on
    r_xc_rm1 = rpc(sr3_4, {"id": "xc_rm1", "include_tests": True, "removed": ["xc/src/x_TEST.pion"]})
    assert "protocol_error" not in r_xc_rm1, r_xc_rm1
    assert rpc(sr3_4, {"id": "xc_rm2", "include_tests": True, "removed": ["xc/src/x_test.pion"]})["ok"] is True
    assert rpc(sr3_4, {"id": "xc_fr", "include_tests": True, "full_replace": True, "files": {"xc/src/x_TEST.pion": "pub fn x() -> Int { 1 }\n"}})["ok"] is True
else:
    sr3_4 = start_srv(r3_p4, os.path.join(root, "cas_r3_p4"))
    r_xc_off = rpc(sr3_4, {"id": "xc_off", "include_tests": False, "files": {"xc/src/x_test.pion": 'test "x" { debug_assert(x() == 1, "ok") }\n'}})
    assert r_xc_off["ok"] is False and "case-insensitive path collision" in r_xc_off.get("protocol_error", ""), r_xc_off
    r_xc_on = rpc(sr3_4, {"id": "xc_on", "include_tests": True, "files": {"xc/src/x_test.pion": 'test "x" { debug_assert(x() == 1, "ok") }\n'}})
    assert r_xc_on["ok"] is False and "case-insensitive path collision" in r_xc_on.get("protocol_error", ""), r_xc_on
    assert rpc(sr3_4, {"id": "xc_fr", "include_tests": True, "full_replace": True, "files": {"xc/src/x_TEST.pion": "pub fn x() -> Int { 1 }\n"}})["ok"] is True
stop_srv(sr3_4)
print(f"  R3 P1-4 cross-table case collision (case_sensitive={is_case_sensitive}): OK")

# R3 P2-1 + R4 P2-2: sig-preserving upstream edit -> hit re-recognition `{}` ->
# 9 consecutive upstream export edits -> back to `{}` retains pinned baseline (`checked_pkgs=0`)
# for both prod and test views.
r3_p5 = os.path.join(root, "r3_p5_basepin")
wf(os.path.join(r3_p5, "pion.toml"), '[workspace]\nmembers = ["up", "dn"]\n')
wf(os.path.join(r3_p5, "up", "pion.toml"), '[package]\nname = "up"\nversion = "0.1.0"\n')
wf(os.path.join(r3_p5, "up", "src", "lib.pion"), "pub fn v() -> Int { 0 }\n")
wf(os.path.join(r3_p5, "dn", "pion.toml"),
   '[package]\nname = "dn"\nversion = "0.1.0"\n\n[dependencies]\nup = { path = "../up" }\n')
wf(os.path.join(r3_p5, "dn", "src", "lib.pion"), 'import "up" as u\npub fn d() -> Int { u::v() }\n')
wf(os.path.join(r3_p5, "dn", "tests", "dn_test.pion"), 'test "dn" { debug_assert(d() == 0, "ok") }\n')
for inc in (False, True):
    sr3_5 = start_srv(r3_p5, os.path.join(root, f"cas_r3_p5_{int(inc)}"), trace=True)
    assert rpc(sr3_5, {"id": "bp_body", "include_tests": inc, "files": {"up/src/lib.pion": "pub fn v() -> Int { 1 }\n"}})["ok"] is True
    assert rpc(sr3_5, {"id": "bp0", "include_tests": inc})["ok"] is True
    for i in range(1, 10):
        src_i = f"pub fn v() -> Int {{ 0 }}\npub fn extra{i}() -> Int {{ {i} }}\n"
        assert rpc(sr3_5, {"id": f"bp{i}", "include_tests": inc, "files": {"up/src/lib.pion": src_i}})["ok"] is True
    assert rpc(sr3_5, {"id": "bp_back", "include_tests": inc})["ok"] is True
    stop_srv(sr3_5)
    bp_traces = parse_ws_traces(sr3_5.stderr.read())
    assert len(bp_traces) == 12 and all(t["checked_pkgs"] >= 2 for t in bp_traces[2:11]) and bp_traces[-1]["checked_pkgs"] == 0 and bp_traces[-1]["parse_calls"] == 0, (inc, bp_traces)
print("  R3 P2-1 pinned baseline retained after sig-keep + 9 export edits (prod+test, checked_pkgs=0): OK")

# Incremental whole-workspace reload (0-change cache keep, same-len overwrite,
# sig propagation, add/delete .pion, nested subpkg & manifest edit, corrupt manifest atomic fallback,
# glob members & pion.lock, byte-for-byte parity with cold `pionc check --workspace --json`).
inc_ws = os.path.join(root, "inc_reload_ws")
wf(os.path.join(inc_ws, "pion.toml"), '[workspace]\nmembers = ["core", "mid", "leaf"]\n')
wf(os.path.join(inc_ws, "core", "pion.toml"), '[package]\nname = "core"\nversion = "0.1.0"\n')
core_v0 = "pub fn k(x : Int) -> Int {\n  x + 10\n}\n"
wf(os.path.join(inc_ws, "core", "src", "lib.pion"), core_v0)
wf(os.path.join(inc_ws, "mid", "pion.toml"), '[package]\nname = "mid"\nversion = "0.1.0"\n\n[dependencies]\ncore = { path = "../core" }\n')
wf(os.path.join(inc_ws, "mid", "src", "lib.pion"), 'import "core" as c\npub fn m(x : Int) -> Int { c::k(x) + 1 }\n')
wf(os.path.join(inc_ws, "leaf", "pion.toml"), '[package]\nname = "leaf"\nversion = "0.1.0"\n\n[dependencies]\nmid = { path = "../mid" }\n')
wf(os.path.join(inc_ws, "leaf", "src", "lib.pion"), 'import "mid" as m\npub fn l(x : Int) -> Int { m::m(x) + 2 }\n')

s_inc = start_srv(inc_ws, os.path.join(root, "cas_inc_reload"), trace=True)
def inc_check_parity(tag):
    r = rpc(s_inc, {"id": tag})
    c_ok, c_diags, _ = cold(inc_ws, os.path.join(root, f"cas_inc_cold_{tag}"))
    assert (r["ok"], norm_obj(r["diagnostics"], inc_ws)) == (c_ok, c_diags), (tag, r, c_diags)
    return r

assert inc_check_parity("i0")["ok"] is True
# (1) 0-change reload preserves level-0 answer cache (`checked_pkgs=0`, `parse_calls=0`)
assert rpc(s_inc, {"id": "r_noop", "reload": True})["reloaded"] is True
assert inc_check_parity("i1_noop")["ok"] is True
# (2a) same-length same-second overwrite (clean body edit -> early cut-off checks only 1 pkg)
core_v1 = "pub fn k(x : Int) -> Int {\n  x + 20\n}\n"
assert len(core_v1) == len(core_v0)
wf(os.path.join(inc_ws, "core", "src", "lib.pion"), core_v1)
assert rpc(s_inc, {"id": "r_body", "reload": True})["reloaded"] is True
assert inc_check_parity("i2_body")["ok"] is True
# (2b) same-length same-second overwrite introducing a type error
core_bad = 'pub fn k(x : Int) -> Int {\n  x + ""\n}\n'
assert len(core_bad) == len(core_v0)
wf(os.path.join(inc_ws, "core", "src", "lib.pion"), core_bad)
assert rpc(s_inc, {"id": "r_bad", "reload": True})["reloaded"] is True
assert inc_check_parity("i2_bad")["ok"] is False
# (2c) signature change propagating to downstream `mid`
core_sig = "pub fn k(x : String) -> Int {\n  x.length()\n}\n"
wf(os.path.join(inc_ws, "core", "src", "lib.pion"), core_sig)
assert rpc(s_inc, {"id": "r_sig", "reload": True})["reloaded"] is True
r_sig = inc_check_parity("i2_sig")
assert r_sig["ok"] is False and any("mid/src/lib.pion" in d.get("file", "") for d in r_sig["diagnostics"]), r_sig
wf(os.path.join(inc_ws, "core", "src", "lib.pion"), core_v0)
assert rpc(s_inc, {"id": "r_restore", "reload": True})["reloaded"] is True
assert inc_check_parity("i2_rest")["ok"] is True
# (3) add and delete `.pion` file
wf(os.path.join(inc_ws, "mid", "src", "added.pion"), 'pub fn extra() -> Int { "oops" }\n')
assert rpc(s_inc, {"id": "r_add", "reload": True})["reloaded"] is True
assert inc_check_parity("i3_add")["ok"] is False
os.remove(os.path.join(inc_ws, "mid", "src", "added.pion"))
assert rpc(s_inc, {"id": "r_del", "reload": True})["reloaded"] is True
assert inc_check_parity("i3_del")["ok"] is True
assert "protocol_error" in rpc(s_inc, {"id": "r_del_chk", "removed": ["mid/src/added.pion"]})
# (4) nested subpackage `pion.toml` boundary added and removed
wf(os.path.join(inc_ws, "mid", "src", "sub", "pion.toml"), '[package]\nname = "sub"\nversion = "0.1.0"\n')
wf(os.path.join(inc_ws, "mid", "src", "sub", "bad.pion"), 'pub fn sb() -> Int { "no" }\n')
assert rpc(s_inc, {"id": "r_sub_add", "reload": True})["reloaded"] is True
assert inc_check_parity("i4_sub_add")["ok"] is True
assert rpc(s_inc, {"id": "r_sub_ov", "files": {"mid/src/sub/bad.pion": 'pub fn sb() -> Int { "no" }\n'}})["ok"] is True
os.remove(os.path.join(inc_ws, "mid", "src", "sub", "pion.toml"))
assert rpc(s_inc, {"id": "r_sub_rm", "reload": True})["reloaded"] is True
assert inc_check_parity("i4_sub_rm")["ok"] is False
shutil.rmtree(os.path.join(inc_ws, "mid", "src", "sub"))
assert rpc(s_inc, {"id": "r_sub_clean", "reload": True})["reloaded"] is True
assert inc_check_parity("i4_sub_clean")["ok"] is True
# (5) Phase-1 atomicity: valid edit in `core` + corrupt `mid/pion.toml` leaves old snapshot intact
wf(os.path.join(inc_ws, "core", "src", "lib.pion"), core_bad)
mid_mf_orig = open(os.path.join(inc_ws, "mid", "pion.toml")).read()
wf(os.path.join(inc_ws, "mid", "pion.toml"), "not valid toml [[[")
r_atom = rpc(s_inc, {"id": "r_atom", "reload": True})
assert r_atom["ok"] is False and "protocol_error" in r_atom, r_atom
assert rpc(s_inc, {"id": "i5_still_ok"})["ok"] is True
wf(os.path.join(inc_ws, "mid", "pion.toml"), mid_mf_orig)
wf(os.path.join(inc_ws, "core", "src", "lib.pion"), core_v0)
# (6) glob members + adding a new member package & root pion.lock
wf(os.path.join(inc_ws, "pion.toml"), '[workspace]\nmembers = ["*"]\n')
assert rpc(s_inc, {"id": "r_glob0", "reload": True})["reloaded"] is True
wf(os.path.join(inc_ws, "extra_pkg", "pion.toml"), '[package]\nname = "extra_pkg"\nversion = "0.1.0"\n')
wf(os.path.join(inc_ws, "extra_pkg", "src", "lib.pion"), 'pub fn ep() -> Int { "bad" }\n')
assert rpc(s_inc, {"id": "r_glob1", "reload": True})["reloaded"] is True
assert inc_check_parity("i6_glob")["ok"] is False
shutil.rmtree(os.path.join(inc_ws, "extra_pkg"))
assert rpc(s_inc, {"id": "r_glob2", "reload": True})["reloaded"] is True
assert inc_check_parity("i6_glob_rm")["ok"] is True
wf(os.path.join(inc_ws, "pion.lock"), "invalid lock [[[")
r_lock = rpc(s_inc, {"id": "r_lock", "reload": True})
assert r_lock["ok"] is False and "protocol_error" in r_lock, r_lock
assert rpc(s_inc, {"id": "i6_lock_keep"})["ok"] is True
os.remove(os.path.join(inc_ws, "pion.lock"))
stop_srv(s_inc)
inc_traces = parse_ws_traces(s_inc.stderr.read())
assert inc_traces[1]["checked_pkgs"] == 0 and inc_traces[1]["parse_calls"] == 0, inc_traces[1]
assert inc_traces[2]["checked_pkgs"] == 1 and inc_traces[2]["cutoff"] == 1, inc_traces[2]
print("  incremental ws reload (noop/same-len/sig/add-del/subpkg/atomic/glob/lock): OK")
PY

# 2. 19-case `for x in arr` adversarial matrix + pipe regression (Native dev/release + Wasm32 dev/release)
cat > "$TMP_DIR/for_in_matrix.pion" <<'PION'
fn check(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

fn mk_arr(counter : Array[Int]) -> Array[Int] {
  counter.push(1)
  [10, 20, 30]
}

fn pipe_sum(xs : Array[(Int, Int)]) -> Int {
  let mut s = 0
  for p in xs {
    s = s + p.0 * 100 + p.1
  }
  s
}

fn main(world : World) -> Int {
  // Case 1: iterable evaluated once (non-place call)
  let c : Array[Int] = []
  let mut s1 = 0
  for x in mk_arr(c) {
    s1 = s1 + x
  }
  check(c.length() == 1 && s1 == 60, "case 1")

  // Case 2: push inside loop does not extend iteration count (entry-length fixed)
  let a2 = [1, 2, 3]
  let mut s2 = 0
  for x in a2 {
    s2 = s2 + x
    a2.push(99)
  }
  check(s2 == 6 && a2.length() == 6, "case 2")

  // Case 3: push with index `for i, x in a`
  let a3 = [5, 6]
  let mut s3 = 0
  for i, x in a3 {
    s3 = s3 + i * 10 + x
    a3.push(100)
  }
  check(s3 == 21 && a3.length() == 4, "case 3")

  // Case 4: empty array
  let a4 : Array[Int] = []
  let mut s4 = 0
  for x in a4 {
    s4 = s4 + x
  }
  check(s4 == 0, "case 4")

  // Case 5: mutate element in place seen by subsequent iterations
  let a5 = [1, 2, 3]
  let mut s5 = 0
  for i, x in a5 {
    s5 = s5 + x
    if i == 0 {
      a5[2] = 30
    }
  }
  check(s5 == 33, "case 5")

  // Case 6: shrink + immediate break does NOT trap
  let a6 = [10, 20, 30]
  let mut s6 = 0
  for x in a6 {
    s6 = s6 + x
    let _ = a6.pop()
    let _ = a6.pop()
    break
  }
  check(s6 == 10 && a6.length() == 1, "case 6")

  // Case 7: shrink at last iteration (no further read) does NOT trap
  let a7 = [7, 8]
  let mut s7 = 0
  for i, x in a7 {
    s7 = s7 + x
    if i == 1 {
      let _ = a7.pop()
    }
  }
  check(s7 == 15 && a7.length() == 1, "case 7")

  // Case 8: continue skips body tail and advances index
  let a8 = [1, 2, 3, 4]
  let mut s8 = 0
  for x in a8 {
    if x % 2 == 0 {
      continue
    }
    s8 = s8 + x
  }
  check(s8 == 4, "case 8")

  // Case 9: nested for-in over same array
  let a9 = [1, 2, 3]
  let mut s9 = 0
  for x in a9 {
    for y in a9 {
      s9 = s9 + x * y
    }
  }
  check(s9 == 36, "case 9")

  // Case 10: FixedArray iteration
  let a10 : FixedArray[Int] = [4, 5, 6]
  let mut s10 = 0
  for i, x in a10 {
    s10 = s10 + i + x
  }
  check(s10 == 18, "case 10")

  // Case 11: ImmArray iteration
  let a11 : ImmArray[Int] = [2, 4, 6]
  let mut s11 = 0
  for x in a11 {
    s11 = s11 + x
  }
  check(s11 == 12, "case 11")

  // Case 12: String elements (RC-managed)
  let a12 = ["a", "bb", "ccc"]
  let mut s12 = 0
  for s in a12 {
    s12 = s12 + s.length()
    a12.push("zzzz")
  }
  check(s12 == 6 && a12.length() == 6, "case 12")

  // Case 13: rebinding `let mut a` inside loop still iterates original entry object
  let mut a13 = [10, 20]
  let mut s13 = 0
  for x in a13 {
    s13 = s13 + x
    a13 = [999]
  }
  check(s13 == 30 && a13.length() == 1, "case 13")

  // Case 14: array of tuples
  let a14 = [(1, 2), (3, 4)]
  let mut s14 = 0
  for p in a14 {
    s14 = s14 + p.0 + p.1
  }
  check(s14 == 10, "case 14")

  // Case 15: early return from helper after shrinking does NOT trap
  let s15 = helper_shrink_return([10, 20, 30])
  check(s15 == 10, "case 15")

  // Case 16: pop then push (same length) stays valid
  let a16 = [1, 2, 3]
  let mut s16 = 0
  for x in a16 {
    s16 = s16 + x
    let _ = a16.pop()
    a16.push(9)
  }
  check(s16 == 12, "case 16")

  // Case 17: shadowed loop variable inside body
  let a17 = [3, 4]
  let mut s17 = 0
  for x in a17 {
    let x = x * 2
    s17 = s17 + x
  }
  check(s17 == 14, "case 17")

  // Case 18: pipe regression `[(1, 10), (2, 20), (1, 30)] |> pipe_sum`
  let s18 = [(1, 10), (2, 20), (1, 30)] |> pipe_sum
  check(s18 == 460, "case 18 pipe")

  io_println(world, "MATRIX_OK")
  0
}

fn helper_shrink_return(a : Array[Int]) -> Int {
  for x in a {
    let _ = a.pop()
    let _ = a.pop()
    return x
  }
  0
}
PION

# Case 19: shrinking below init_len and continuing MUST trap (non-zero exit)!
cat > "$TMP_DIR/for_in_shrink_trap.pion" <<'PION'
fn main(world : World) -> Int {
  let a = [10, 20, 30]
  let mut s = 0
  for x in a {
    s = s + x
    let _ = a.pop()
  }
  io_println(world, s.to_string())
  0
}
PION

# Native dev
OUT_DEV="$("$PIONC" run "$TMP_DIR/for_in_matrix.pion")"
[ "$OUT_DEV" = "MATRIX_OK" ] || { echo "FAIL native dev: $OUT_DEV"; exit 1; }

# Native release
"$PIONC" build --release -o "$TMP_DIR/matrix_rel" "$TMP_DIR/for_in_matrix.pion"
OUT_REL="$("$TMP_DIR/matrix_rel")"
[ "$OUT_REL" = "MATRIX_OK" ] || { echo "FAIL native release: $OUT_REL"; exit 1; }

# Case 19 trap check (native dev & release)
if "$PIONC" run "$TMP_DIR/for_in_shrink_trap.pion" >/dev/null 2>&1; then
  echo "FAIL: Case 19 shrink-without-break must trap in native dev"
  exit 1
fi
"$PIONC" build --release -o "$TMP_DIR/trap_rel" "$TMP_DIR/for_in_shrink_trap.pion"
if "$TMP_DIR/trap_rel" >/dev/null 2>&1; then
  echo "FAIL: Case 19 shrink-without-break must trap in native release"
  exit 1
fi

# Wasm32 dev & release (when node is available)
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 -o "$TMP_DIR/matrix_dev.wasm" "$TMP_DIR/for_in_matrix.pion"
  OUT_WDEV="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/matrix_dev.wasm")"
  [ "$OUT_WDEV" = "MATRIX_OK" ] || { echo "FAIL wasm32 dev: $OUT_WDEV"; exit 1; }

  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/matrix_rel.wasm" "$TMP_DIR/for_in_matrix.pion"
  OUT_WREL="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/matrix_rel.wasm")"
  [ "$OUT_WREL" = "MATRIX_OK" ] || { echo "FAIL wasm32 release: $OUT_WREL"; exit 1; }

  "$PIONC" build --target wasm32 -o "$TMP_DIR/trap_dev.wasm" "$TMP_DIR/for_in_shrink_trap.pion"
  if node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/trap_dev.wasm" >/dev/null 2>&1; then
    echo "FAIL: Case 19 shrink-without-break must trap in wasm32 dev"
    exit 1
  fi

  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/trap_rel.wasm" "$TMP_DIR/for_in_shrink_trap.pion"
  if node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/trap_rel.wasm" >/dev/null 2>&1; then
    echo "FAIL: Case 19 shrink-without-break must trap in wasm32 release"
    exit 1
  fi
  echo "  for-in 19-case matrix + pipe regression (native + wasm32 dev/release): OK"
else
  echo "  for-in 19-case matrix + pipe regression (native): OK (node absent)"
fi

# Optional one-command ASan/LSan verification (`PION_E2E_ASAN=1 sh tests/e2e/pionc_check_server/run_e2e.sh <pionc>`)
if [ "${PION_E2E_ASAN:-0}" = "1" ]; then
  QBE_BIN="${PION_QBE:-}"
  if [ -n "$QBE_BIN" ] && [ -x "$QBE_BIN" ]; then
    # LeakSanitizer is unavailable on Darwin (Apple Clang rejects -fsanitize=leak and aborts on detect_leaks=1).
    case "$(uname -s)/$(uname -m)" in
      Linux/x86_64)
        QBE_T=amd64_sysv
        SAN_FLAGS="-fsanitize=address,leak"
        ASAN_OPTS="detect_leaks=1"
        ;;
      Linux/aarch64 | Linux/arm64)
        QBE_T=arm64
        SAN_FLAGS="-fsanitize=address,leak"
        ASAN_OPTS="detect_leaks=1"
        ;;
      Darwin/arm64)
        QBE_T=arm64_apple
        SAN_FLAGS="-fsanitize=address"
        ASAN_OPTS="detect_leaks=0"
        ;;
      Darwin/x86_64)
        QBE_T=amd64_apple
        SAN_FLAGS="-fsanitize=address"
        ASAN_OPTS="detect_leaks=0"
        ;;
      *)
        echo "  for-in 19-case matrix + Case 19 trap (ASan): skipped on $(uname -s)/$(uname -m)"
        QBE_T=""
        ;;
    esac
    if [ -n "$QBE_T" ]; then
      "$PIONC" build --emit-ssa "$TMP_DIR/for_in_matrix.ssa" "$TMP_DIR/for_in_matrix.pion"
      "$QBE_BIN" -t "$QBE_T" "$TMP_DIR/for_in_matrix.ssa" -o "$TMP_DIR/for_in_matrix.s"
      cc "$SAN_FLAGS" -fno-omit-frame-pointer -O1 -g -c "$ROOT_DIR/runtime/pion_rt.c" -o "$TMP_DIR/pion_rt_asan.o"
      cc "$SAN_FLAGS" -fno-omit-frame-pointer -O1 -g "$TMP_DIR/for_in_matrix.s" "$TMP_DIR/pion_rt_asan.o" -lm -o "$TMP_DIR/for_in_matrix_asan"
      OUT_ASAN="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/for_in_matrix_asan")"
      [ "$OUT_ASAN" = "MATRIX_OK" ] || { echo "FAIL ASan/LSan: $OUT_ASAN"; exit 1; }
      "$PIONC" build --emit-ssa "$TMP_DIR/for_in_shrink_trap.ssa" "$TMP_DIR/for_in_shrink_trap.pion"
      "$QBE_BIN" -t "$QBE_T" "$TMP_DIR/for_in_shrink_trap.ssa" -o "$TMP_DIR/for_in_shrink_trap.s"
      cc "$SAN_FLAGS" -fno-omit-frame-pointer -O1 -g "$TMP_DIR/for_in_shrink_trap.s" "$TMP_DIR/pion_rt_asan.o" -lm -o "$TMP_DIR/for_in_shrink_trap_asan"
      if ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/for_in_shrink_trap_asan" >"$TMP_DIR/trap_asan.out" 2>"$TMP_DIR/trap_asan.err"; then
        echo "FAIL: Case 19 shrink-without-break must trap under ASan/LSan"
        exit 1
      fi
      if grep -qE "ERROR: (AddressSanitizer|LeakSanitizer)" "$TMP_DIR/trap_asan.err"; then
        echo "FAIL: Case 19 triggered ASan/LSan error:"
        cat "$TMP_DIR/trap_asan.err"
        exit 1
      fi
      if ! grep -qE "out of bounds" "$TMP_DIR/trap_asan.err"; then
        echo "FAIL: Case 19 did not emit expected out-of-bounds panic:"
        cat "$TMP_DIR/trap_asan.err"
        exit 1
      fi
      echo "  for-in 19-case matrix + Case 19 trap (ASan/LSan): OK"
    fi
  else
    echo "FAIL: PION_E2E_ASAN=1 requires executable PION_QBE"
    exit 1
  fi
fi

echo "[PASS] pionc_check_server e2e"
