"""Adversarial declaration-change tests for grouped package incremental builds:
decls.py <pionc> <empty dir>."""
import os
import re
import shutil
import subprocess
import sys

PIONC, TMP = sys.argv[1:]
PADS = 90


def write(path, text):
    full = os.path.join(TMP, path)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    tmp = full + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(text)
    os.replace(tmp, full)


def seed_ccver(cache_dir):
    if os.environ.get("TOOLCHAINS"):
        return
    seed = os.environ.get("PION_E2E_CCVER_SEED", "")
    if not seed or not os.path.isdir(seed):
        return
    dst = os.path.join(cache_dir, "ccver")
    if os.path.exists(dst):
        return
    try:
        os.makedirs(dst, exist_ok=True)
        for name in os.listdir(seed):
            sp = os.path.join(seed, name)
            dp = os.path.join(dst, name)
            if os.path.isfile(sp) and not os.path.islink(sp) and not os.path.exists(dp):
                shutil.copyfile(sp, dp)
    except OSError:
        pass


def run_build(pkg_dir, cache, out_name, jobs=2, extra=()):
    cache_dir = os.path.join(TMP, cache)
    seed_ccver(cache_dir)
    env = dict(os.environ, PION_NO_PROVENANCE="1", PION_CAS_TRACE="1", PION_CACHE_DIR=cache_dir)
    out = os.path.join(TMP, out_name)
    cmd = [PIONC, "build", "--release", "--jobs", str(jobs), "-o", out, *extra, pkg_dir]
    done = subprocess.run(cmd, cwd=TMP, env=env, capture_output=True, text=True)
    if done.returncode:
        sys.exit(f"FAIL decls build {pkg_dir} ({cache}):\n{done.stdout}{done.stderr}")
    m = re.search(r"^\[cas\] units=(\S+) made=(\d+)/(\d+)", done.stderr, re.M)
    made, total = (int(m[2]), int(m[3])) if m else (-1, -1)
    with open(out, "rb") as f:
        data = f.read()
    run = subprocess.run([out], capture_output=True, text=True)
    if run.returncode:
        sys.exit(f"FAIL decls run {out_name}: rc={run.returncode}\n{run.stderr}")
    return data, run.stdout, made, total


def run_test_build(pkg_dir, cache, out_name, jobs=2):
    cache_dir = os.path.join(TMP, cache)
    seed_ccver(cache_dir)
    env = dict(os.environ, PION_NO_PROVENANCE="1", PION_CAS_TRACE="1", PION_CACHE_DIR=cache_dir)
    cmd = [PIONC, "test", "--release", "--jobs", str(jobs), pkg_dir]
    done = subprocess.run(cmd, cwd=TMP, env=env, capture_output=True, text=True)
    if done.returncode:
        sys.exit(f"FAIL decls test ({out_name}, {cache}): rc={done.returncode}\n{done.stdout}{done.stderr}")
    m = re.search(r"^\[cas\] units=\S+ made=(\d+)/(\d+)", done.stderr, re.M)
    ok = re.search(r"okey=([0-9a-f]+)", done.stderr)
    made, total = (int(m[1]), int(m[2])) if m else (-1, -1)
    return ok[1] if ok else "", made, total, done.stderr


# --- Part 1: Grouped library declaration dependency checks ---
def common_src(
    outer_extra="",
    inner_extra="",
    vpair_order="a : Int\n  b : Int",
    callee_sig="a : Int, b : Int = 10",
    callee_body="a + b",
    callee_pad="",
    cval_decl="let CVAL : Int = 42",
    show_ret='"item"',
    late_const="",
    extra_fn="",
):
    return f"""pub struct Inner {{
  pub x : Int{inner_extra}
}}
pub struct Outer {{
  pub inner : Inner{outer_extra}
}}
pub val struct VPair {{
  {vpair_order}
}}
{callee_pad}pub fn callee({callee_sig}) -> Int {{
  if a < 0 {{ panic("neg") }}
  {callee_body}
}}
{cval_decl}
pub trait Showable {{
  fn show(self : Self) -> String
}}
pub struct Item {{
  pub v : Int
}}
impl Showable for Item {{
  fn show(self : Item) -> String {{ {show_ret} }}
}}
{late_const}{extra_fn}pub fn use_cval() -> Int {{ CVAL.to_string().length() }}
"""


def leaf_src(extra="", b_init=""):
    return f"""pub struct Leaf {{
  pub a : Int{extra}
}}
pub fn make_leaf() -> Leaf {{ Leaf::{{ a: 7{b_init} }} }}
pub fn use_leaf(l : Leaf) -> Int {{ l.a }}
"""


write("lib/pion.toml", '[package]\nname = "lib"\nversion = "0.1.0"\n')
write("lib/src/common.pion", common_src())
write("lib/src/zmid.pion", """pub fn use_outer(o : Outer) -> Int { o.inner.x }
pub fn use_vpair(p : VPair) -> Int { p.a * 10 + p.b }
pub fn use_callee(x : Int) -> Int { callee(x) }
pub fn use_show(it : Item) -> String { it.show() }
pub fn use_all() -> Int {
  use_outer(Outer::{ inner: Inner::{ x: 3 } }) +
  use_vpair(VPair::{ a: 2, b: 5 }) +
  use_callee(4) + CVAL.to_string().length() + use_show(Item::{ v: 1 }).length()
}
""")
write("lib/src/mleaf.pion", leaf_src())
for i in range(PADS):
    write(f"lib/src/pad{i:02}.pion", f"pub fn pad{i:02}(n : Int) -> Int {{ n + {i + 1} }}\n")

write("app/pion.toml", '[package]\nname = "app"\nversion = "0.1.0"\n[dependencies]\nlib = { path = "../lib" }\n')
pads_sum = " + ".join(f"lib::pad{i:02}({i})" for i in range(PADS))
write("app/src/main.pion", f"""import "lib"
fn main(w : World) -> Unit {{
  let s = lib::use_all() + lib::use_leaf(lib::make_leaf()) + {pads_sum}
  io_println(w, s.to_string() + ":" + lib::use_show(lib::Item::{{ v: 1 }}))
}}
""")

def check_lib(label, files, expect_spared=False, expect_out=None):
    for rel, text in files.items():
        write(rel, text)
    w_bytes, w_out, made, total = run_build("app", "warm_lib", f"w_{label}")
    cold_cache = f"cold_lib_{label}"
    c_bytes, c_out, _, _ = run_build("app", cold_cache, f"c_{label}", jobs=1)
    shutil.rmtree(os.path.join(TMP, cold_cache), ignore_errors=True)
    if total < 4:
        sys.exit(f"FAIL decls ({label}): expected >=2 group units (>=4 total), got {total}")
    if w_bytes != c_bytes:
        sys.exit(f"FAIL decls ({label}): warm binary differs from cold ({len(w_bytes)} vs {len(c_bytes)} B)")
    if w_out != c_out:
        sys.exit(f"FAIL decls ({label}): stdout mismatch {w_out!r} vs {c_out!r}")
    if expect_out is not None and w_out.strip() != expect_out:
        sys.exit(f"FAIL decls ({label}): expected stdout {expect_out!r}, got {w_out.strip()!r}")
    if expect_spared and not (0 < made < total):
        sys.exit(f"FAIL decls ({label}): expected spared units (0 < made < {total}), got {made}/{total}")
    return made, total


base_made, base_total = check_lib("base", {})
spared_report = []

# 1. Unrelated leaf file adds struct field + method
m, t = check_lib("leaf_field_method", {
    "lib/src/mleaf.pion": leaf_src("\n  pub b : Int", ", b: 9") + "pub fn Leaf::sum(self : Leaf) -> Int { self.a + self.b }\n",
}, expect_spared=True)
spared_report.append(f"leaf={m}/{t}")

# 2. Referenced struct adds field
write("lib/src/zmid.pion", """pub fn use_outer(o : Outer) -> Int { o.inner.x }
pub fn use_vpair(p : VPair) -> Int { p.a * 10 + p.b }
pub fn use_callee(x : Int) -> Int { callee(x) }
pub fn use_show(it : Item) -> String { it.show() }
pub fn use_all() -> Int {
  use_outer(Outer::{ inner: Inner::{ x: 3 }, tag: 9 }) +
  use_vpair(VPair::{ a: 2, b: 5 }) +
  use_callee(4) + CVAL.to_string().length() + use_show(Item::{ v: 1 }).length()
}
""")
m, t = check_lib("outer_add_field", {
    "lib/src/common.pion": common_src(outer_extra="\n  pub tag : Int"),
})
spared_report.append(f"outer={m}/{t}")

# 3. Referenced val struct reorders fields
m, t = check_lib("vpair_reorder", {
    "lib/src/common.pion": common_src(outer_extra="\n  pub tag : Int", vpair_order="b : Int\n  a : Int"),
})
spared_report.append(f"vpair={m}/{t}")

# 4. Transitive nested struct changes field
write("lib/src/zmid.pion", """pub fn use_outer(o : Outer) -> Int { o.inner.x }
pub fn use_vpair(p : VPair) -> Int { p.a * 10 + p.b }
pub fn use_callee(x : Int) -> Int { callee(x) }
pub fn use_show(it : Item) -> String { it.show() }
pub fn use_all() -> Int {
  use_outer(Outer::{ inner: Inner::{ x: 3, y: 11 }, tag: 9 }) +
  use_vpair(VPair::{ a: 2, b: 5 }) +
  use_callee(4) + CVAL.to_string().length() + use_show(Item::{ v: 1 }).length()
}
""")
m, t = check_lib("nested_inner_field", {
    "lib/src/common.pion": common_src(outer_extra="\n  pub tag : Int", inner_extra="\n  pub y : Int", vpair_order="b : Int\n  a : Int"),
})
spared_report.append(f"inner={m}/{t}")

# 5. Callee fn signature changes (extra defaulted param)
m, t = check_lib("callee_sig", {
    "lib/src/common.pion": common_src(outer_extra="\n  pub tag : Int", inner_extra="\n  pub y : Int",
                                      vpair_order="b : Int\n  a : Int",
                                      callee_sig="a : Int, b : Int = 10, c : Int = 3", callee_body="a + b + c"),
})
spared_report.append(f"sig={m}/{t}")

# 6. Callee default arg expr changes
m, t = check_lib("callee_default", {
    "lib/src/common.pion": common_src(outer_extra="\n  pub tag : Int", inner_extra="\n  pub y : Int",
                                      vpair_order="b : Int\n  a : Int",
                                      callee_sig="a : Int, b : Int = 20, c : Int = 3", callee_body="a + b + c"),
})
spared_report.append(f"default={m}/{t}")

# 7. Callee default arg line shifts
m, t = check_lib("callee_line", {
    "lib/src/common.pion": common_src(outer_extra="\n  pub tag : Int", inner_extra="\n  pub y : Int",
                                      vpair_order="b : Int\n  a : Int", callee_pad="\n\n\n",
                                      callee_sig="a : Int, b : Int = 20, c : Int = 3", callee_body="a + b + c"),
})
spared_report.append(f"line={m}/{t}")

# 8. Const type changes (Int -> Int64) and value changes
m, t = check_lib("const_type", {
    "lib/src/common.pion": common_src(outer_extra="\n  pub tag : Int", inner_extra="\n  pub y : Int",
                                      vpair_order="b : Int\n  a : Int", callee_pad="\n\n\n",
                                      callee_sig="a : Int, b : Int = 20, c : Int = 3", callee_body="a + b + c",
                                      cval_decl="pub let CVAL : Int64 = 999L"),
})
spared_report.append(f"const={m}/{t}")

# 9. Impl method changes
m, t = check_lib("impl_method", {
    "lib/src/common.pion": common_src(outer_extra="\n  pub tag : Int", inner_extra="\n  pub y : Int",
                                      vpair_order="b : Int\n  a : Int", callee_pad="\n\n\n",
                                      callee_sig="a : Int, b : Int = 20, c : Int = 3", callee_body="a + b + c",
                                      cval_decl="pub let CVAL : Int64 = 999L", show_ret='"ITEM2"'),
})
spared_report.append(f"impl={m}/{t}")

# --- Part 2: DH (0 -> 1 non-thread-local const with extern "C" fn) ---
write("dhlib/pion.toml", '[package]\nname = "dhlib"\nversion = "0.1.0"\n')
write("dhlib/src/entry.pion", 'pub fn helper() -> Int { 5 }\nextern "C" fn dh_cb() -> Int = "dh_cb" { helper() }\n')
for i in range(PADS):
    write(f"dhlib/src/d{i:02}.pion", f"pub fn d{i:02}(n : Int) -> Int {{ n + {i} }}\n")
write("dhapp/pion.toml", '[package]\nname = "dhapp"\nversion = "0.1.0"\n[dependencies]\ndhlib = { path = "../dhlib" }\n')
write("dhapp/src/main.pion", 'import "dhlib"\nfn main(w : World) -> Unit { io_println(w, (dhlib::helper() + dhlib::d00(1)).to_string()) }\n')
w0, _, _, _ = run_build("dhapp", "warm_dh", "w_dh0")
c0, _, _, _ = run_build("dhapp", "cold_dh0", "c_dh0", jobs=1)
if w0 != c0:
    sys.exit("FAIL decls (dh0): warm != cold")
write("dhlib/src/d19.pion", "pub fn d19(n : Int) -> Int { n + 19 }\nlet FIRST_CONST : Int = 10 + 1\n")
w1, _, _, _ = run_build("dhapp", "warm_dh", "w_dh1")
c1, _, _, _ = run_build("dhapp", "cold_dh1", "c_dh1", jobs=1)
if w1 != c1:
    sys.exit("FAIL decls (dh1): warm != cold after adding first const")

# --- Part 3: Grouped test package (leaf test, world test, duplicate test name) ---
write("tpkg/pion.toml", '[package]\nname = "tpkg"\nversion = "0.1.0"\n')
for i in range(PADS + 2):
    write(f"tpkg/src/t{i:02}.pion", f'fn tv{i:02}() -> Int {{ {i} }}\ntest "case_{i:02}" {{ assert(tv{i:02}() == {i}, "ok") }}\n')
write("tpkg/src/tw.pion", 'pub fn tw_v() -> Int { 7 }\n')
ok_base, _, t_total, _ = run_test_build("tpkg", "warm_t", "t_base")
if t_total < 4:
    sys.exit(f"FAIL decls (tpkg): expected >=2 group units (>=4 total), got {t_total}")

# 3a. Add normal test in leaf file
write("tpkg/src/t91.pion", 'fn tv91() -> Int { 91 }\ntest "case_91" { assert(tv91() == 91, "ok") }\ntest "extra_leaf" { assert(1 + 1 == 2, "ok") }\n')
ok_w, tm, tt, log_w = run_test_build("tpkg", "warm_t", "t_leaf_w")
ok_c, _, _, _ = run_test_build("tpkg", "cold_t_leaf", "t_leaf_c", jobs=1)
if ok_w != ok_c:
    sys.exit(f"FAIL decls (tpkg leaf): okey mismatch {ok_w} vs {ok_c}")
if not (0 < tm < tt):
    sys.exit(f"FAIL decls (tpkg leaf): expected spared units (0 < made < {tt}), got {tm}/{tt}")

# 3b. Add world test (flips world_sig false -> true)
write("tpkg/src/tw.pion", 'pub fn tw_v() -> Int { 7 }\ntest "world_case" (w : World) { let _ = w; assert(tw_v() == 7, "ok") }\n')
ok_w2, tm2, tt2, _ = run_test_build("tpkg", "warm_t", "t_world_w")
ok_c2, _, _, _ = run_test_build("tpkg", "cold_t_world", "t_world_c", jobs=1)
if ok_w2 != ok_c2:
    sys.exit(f"FAIL decls (tpkg world): okey mismatch {ok_w2} vs {ok_c2}")

# 3c. Add duplicate test name colliding with case_00 (shifts occ suffix)
write("tpkg/src/t91.pion", 'fn tv91() -> Int { 91 }\ntest "case_91" { assert(tv91() == 91, "ok") }\ntest "case_00" { assert(2 + 2 == 4, "ok") }\n')
ok_w3, tm3, tt3, _ = run_test_build("tpkg", "warm_t", "t_dup_w")
ok_c3, _, _, _ = run_test_build("tpkg", "cold_t_dup", "t_dup_c", jobs=1)
if ok_w3 != ok_c3:
    sys.exit(f"FAIL decls (tpkg dup): okey mismatch {ok_w3} vs {ok_c3}")

# --- Part 4: Dp vs Ds (heap struct scalar field spares outer-holder unit; Array field invalidates) ---
def dp_common(extra_fields="", extra_init=""):
    return f"""struct Blob {{
  pad : Double{extra_fields}
}}
pub struct Holder {{
  pub count : Int
  priv extra : Blob
}}
pub fn make_holder(c : Int) -> Holder {{
  let mut k = c
  while k > 100 {{ k = k - 1 }}
  let mut acc = 0
  for i in 0..<k {{ acc = acc + i }}
  if acc < 0 {{ panic("neg") }}
  Holder::{{ count: c, extra: Blob::{{ pad: 1.5{extra_init} }} }}
}}
"""

write("dplib/pion.toml", '[package]\nname = "dplib"\nversion = "0.1.0"\n')
write("dplib/src/a_blob.pion", dp_common())
write("dplib/src/z_holder.pion", """fn keep_holder[T](x : T, h : Holder) -> Int {
  let _ = x
  h.count
}
pub fn use_holder() -> Int { keep_holder(1, make_holder(7)) + keep_holder("s", make_holder(3)) }
""")
for i in range(PADS):
    write(f"dplib/src/p{i:02}.pion", f"pub fn p{i:02}(n : Int) -> Int {{ n + {i} }}\n")
write("dpapp/pion.toml", '[package]\nname = "dpapp"\nversion = "0.1.0"\n[dependencies]\ndplib = { path = "../dplib" }\n')
write("dpapp/src/main.pion", 'import "dplib"\nfn main(w : World) -> Unit { io_println(w, (dplib::use_holder() + dplib::p00(1)).to_string()) }\n')
dpw0, _, _, dpt = run_build("dpapp", "warm_dp", "dp_w0")
dpc0, _, _, _ = run_build("dpapp", "cold_dp0", "dp_c0", jobs=1)
if dpt < 4 or dpw0 != dpc0:
    sys.exit(f"FAIL decls (dp0): total={dpt}, warm!=cold={dpw0 != dpc0}")
# 4a. Add non-float non-RC scalar fields (Int, Bool) to heap struct Blob -> z_holder must be spared (1 group made)!
write("dplib/src/a_blob.pion", dp_common("\n  mut phases_rev : Int\n  mut phases_ready : Bool", ", phases_rev: 0, phases_ready: false"))
dpw1, _, dpm1, dpt1 = run_build("dpapp", "warm_dp", "dp_w1")
dpc1, _, _, _ = run_build("dpapp", "cold_dp1", "dp_c1", jobs=1)
if dpw1 != dpc1:
    sys.exit("FAIL decls (dp1 scalar): warm != cold")
if dpm1 != 1:
    sys.exit(f"FAIL decls (dp1 scalar): expected only a_blob's unit made (1/{dpt1}), got {dpm1}/{dpt1}")
# 4b. Add Array[Int] field to Blob -> DpBlob changes, z_holder's unit MUST re-emit (2 units made) & match cold!
write("dplib/src/a_blob.pion", dp_common("\n  mut phases_rev : Int\n  mut phases_ready : Bool\n  tags : Array[Int]", ", phases_rev: 0, phases_ready: false, tags: [1]"))
dpw2, _, dpm2, dpt2 = run_build("dpapp", "warm_dp", "dp_w2")
dpc2, _, _, _ = run_build("dpapp", "cold_dp2", "dp_c2", jobs=1)
if dpw2 != dpc2:
    sys.exit("FAIL decls (dp2 array): warm != cold")
if dpm2 < 2:
    sys.exit(f"FAIL decls (dp2 array): expected a_blob and z_holder units made (>=2/{dpt2}), got {dpm2}/{dpt2}")

# --- Part 5: modifying Result/Option pass-through wrappers invalidates callers (0 B diff vs cold) ---
def rw_src(tag):
    return f"""pub fn wrap_ng_err(e : String) -> String {{ "{tag}:" + e }}
pub fn wrap_ng(r : Result[Int, String]) -> Result[Int, String] {{
  match r {{ Ok(v) => Ok(v); Err(e) => Err(wrap_ng_err(e)) }}
}}
fn wrap_gen[T](r : Result[T, String]) -> Result[T, String] {{
  match r {{ Ok(v) => Ok(v); Err(e) => Err("{tag}g:" + e) }}
}}
fn wrap_opt[T](o : Option[T], f : () -> Option[T]) -> Option[T] {{
  match o {{ Some(v) => Some(v); None => f() }}
}}
pub fn run_wrap_gen(n : Int) -> Result[Int, String] {{
  let r : Result[Int, String] = if n < 0 {{ Err("neg") }} else {{ Ok(n) }}
  wrap_gen(r)
}}
pub fn run_wrap_opt(n : Int) -> Option[Int] {{
  let o : Option[Int] = if n < 0 {{ None }} else {{ Some(n) }}
  wrap_opt(o, fn() {{ Some({1 if tag == "a" else 2}) }})
}}
"""

write("rwlib/pion.toml", '[package]\nname = "rwlib"\nversion = "0.1.0"\n')
write("rwlib/src/a_wrap.pion", rw_src("a"))
write("rwlib/src/z_call.pion", """pub fn call_all(n : Int) -> String {
  let mut i = 0
  let mut out = ""
  while i < 2 {
    let r0 : Result[Int, String] = if n < 0 { Err("e") } else { Ok(n + i) }
    match wrap_ng(r0) { Ok(v) => out = out + v.to_string(); Err(e) => out = out + e }
    match run_wrap_gen(n) { Ok(v) => out = out + v.to_string(); Err(e) => out = out + e }
    match run_wrap_opt(n) { Some(v) => out = out + v.to_string(); None => out = out + "x" }
    i = i + 1
  }
  out
}
""")
for i in range(PADS):
    write(f"rwlib/src/p{i:02}.pion", f"pub fn p{i:02}(n : Int) -> Int {{ n + {i} }}\n")
write("rwapp/pion.toml", '[package]\nname = "rwapp"\nversion = "0.1.0"\n[dependencies]\nrwlib = { path = "../rwlib" }\n')
write("rwapp/src/main.pion", 'import "rwlib"\nfn main(w : World) -> Unit { io_println(w, rwlib::call_all(-1) + "|" + rwlib::call_all(3) + "|" + rwlib::p00(0).to_string()) }\n')
rw_d0, rw_o0, _, rw_t0 = run_build("rwapp", "warm_rw", "rw_w0")
rw_cd0, rw_co0, _, _ = run_build("rwapp", "cold_rw0", "rw_c0", jobs=1)
if rw_t0 < 4 or rw_o0.strip() != "a:eag:neg1a:eag:neg1|333433|0" or rw_d0 != rw_cd0:
    sys.exit(f"FAIL decls (rw0): out={rw_o0!r} total={rw_t0} bytes_eq={rw_d0 == rw_cd0}")
write("rwlib/src/a_wrap.pion", rw_src("b"))
rw_d1, rw_o1, rw_m1, rw_t1 = run_build("rwapp", "warm_rw", "rw_w1")
rw_cd1, rw_co1, _, _ = run_build("rwapp", "cold_rw1", "rw_c1", jobs=1)
if rw_o1.strip() != "b:ebg:neg2b:ebg:neg2|333433|0" or rw_d1 != rw_cd1:
    sys.exit(f"FAIL decls (rw1): out={rw_o1!r} bytes_eq={rw_d1 == rw_cd1}")
if rw_m1 < 2:
    sys.exit(f"FAIL decls (rw1): expected a_wrap and z_call units re-emitted (>=2/{rw_t1}), got {rw_m1}/{rw_t1}")

# --- Part 6: unreachable private struct/enum edits leave stub codegen key & downstream HIT ---
def pt_src(dead_s, dead_e, live_extra="", live_init=""):
    return f"""struct DeadBox {{ {dead_s} }}
enum DeadTag {{ {dead_e} }}
struct LiveInner {{ x : Int{live_extra} }}
pub struct LiveOuter {{ priv inner : LiveInner }}
pub fn id[T](x : T) -> T {{ x }}
pub fn make_live(v : Int) -> LiveOuter {{ LiveOuter::{{ inner: LiveInner::{{ x: v{live_init} }} }} }}
pub fn read_live(o : LiveOuter) -> Int {{ o.inner.x }}
"""

write("ptlib/pion.toml", '[package]\nname = "ptlib"\nversion = "0.1.0"\n')
write("ptlib/src/a_types.pion", pt_src("k : Int", "DeadA(Int)"))
for i in range(PADS):
    write(f"ptlib/src/p{i:02}.pion", f"pub fn p{i:02}(n : Int) -> Int {{ n + {i} }}\n")
write("ptapp/pion.toml", '[package]\nname = "ptapp"\nversion = "0.1.0"\n[dependencies]\nptlib = { path = "../ptlib" }\n')
write("ptapp/src/main.pion", 'import "ptlib"\nfn main(w : World) -> Unit { let o = ptlib::make_live(ptlib::id(42)); io_println(w, ptlib::read_live(o).to_string()) }\n')

pt_d0, pt_o0, _, pt_t0 = run_build("ptapp", "warm_pt", "pt_w0")
if pt_t0 < 4 or pt_o0.strip() != "42":
    sys.exit(f"FAIL decls (pt0): out={pt_o0!r} total={pt_t0}")
def _stub_codegen(s):
    lines = s.splitlines(True)
    i = 0
    out = []
    while i < len(lines) and lines[i].startswith("// @pion-"):
        if not lines[i].startswith(("// @pion-pure ", "// @pion-fresh ", "// @pion-pos ", "// @pion-hidden ")):
            out.append(lines[i])
        i += 1
    out.extend(lines[i:])
    return "".join(out)

def _find_pt_stubs(cache_dir):
    found = []
    for root, _, files in os.walk(cache_dir):
        for fn in files:
            if fn.endswith(".pionstub"):
                t = open(os.path.join(root, fn), encoding="utf-8").read()
                if "LiveOuter" in t:
                    found.append(t)
    return found

pt_chk_env = dict(os.environ, PION_NO_PROVENANCE="1", PION_CAS_TRACE="1", PION_CACHE_DIR=os.path.join(TMP, "warm_pt"))
pt_chk0 = subprocess.run([PIONC, "check", "--json", "ptapp"], cwd=TMP, env=pt_chk_env, capture_output=True, text=True)
if pt_chk0.returncode:
    sys.exit(f"FAIL decls (pt0 check):\n{pt_chk0.stdout}\n{pt_chk0.stderr}")

pt_stubs = _find_pt_stubs(os.path.join(TMP, "warm_pt"))
if not pt_stubs or any("struct DeadBox" in t or "enum DeadTag" in t for t in pt_stubs):
    sys.exit(f"FAIL decls (pt0): dead private type leaked into stub (found={len(pt_stubs)})")
if any("struct LiveInner" not in t for t in pt_stubs):
    sys.exit("FAIL decls (pt0): reachable private struct LiveInner missing from stub")
pt_cg0 = sorted(set(_stub_codegen(t) for t in pt_stubs))

# Edit only unreachable private struct/enum (add Double field + variant payload).
write("ptlib/src/a_types.pion", pt_src("k : Int; extra : Double", "DeadA(Int, Double); DeadB(Double)"))
pt_chk = subprocess.run([PIONC, "check", "--json", "ptapp"], cwd=TMP, env=pt_chk_env, capture_output=True, text=True)
if pt_chk.returncode or "pkg=ptapp HIT" not in pt_chk.stderr or "pkg=ptapp MISS" in pt_chk.stderr:
    sys.exit(f"FAIL decls (pt1 check): expected ptapp HIT after dead private type edit:\n{pt_chk.stdout}\n{pt_chk.stderr}")
pt_d1, pt_o1, pt_m1, pt_t1 = run_build("ptapp", "warm_pt", "pt_w1")
pt_cd1, _, _, _ = run_build("ptapp", "cold_pt1", "pt_c1", jobs=1)
if pt_o1.strip() != "42" or pt_d1 != pt_cd1:
    sys.exit(f"FAIL decls (pt1): out={pt_o1!r} bytes_eq={pt_d1 == pt_cd1}")
pt_stubs1 = _find_pt_stubs(os.path.join(TMP, "warm_pt"))
if sorted(set(_stub_codegen(t) for t in pt_stubs1)) != sorted(set(pt_cg0)):
    sys.exit("FAIL decls (pt1): stub_codegen_text changed after dead private type edit")

# Edit reachable private struct LiveInner (add Double field) -> stub MUST change and ptapp build MUST MISS!
write("ptlib/src/a_types.pion", pt_src("k : Int; extra : Double", "DeadA(Int, Double); DeadB(Double)", "; pad : Double", ", pad: 0.0"))
pt_b2 = subprocess.run([PIONC, "build", "--release", "--jobs", "2", "-o", os.path.join(TMP, "pt_w2")], cwd=os.path.join(TMP, "ptapp"), env=pt_chk_env, capture_output=True, text=True)
if pt_b2.returncode or "pkg=ptapp MISS" not in pt_b2.stderr:
    sys.exit(f"FAIL decls (pt2 build): expected ptapp MISS after LiveInner edit:\n{pt_b2.stdout}\n{pt_b2.stderr}")
pt_stubs2 = _find_pt_stubs(os.path.join(TMP, "warm_pt"))
if not any("pad : Double" in _stub_codegen(t) for t in pt_stubs2):
    sys.exit("FAIL decls (pt2): updated LiveInner field missing from new stub")

print(f"PASS decls: lib({base_total}u) {', '.join(spared_report)}; dh=ok; tpkg({tt}u) leaf={tm}/{tt} world={tm2}/{tt2} dup={tm3}/{tt3}; dp({dpt1}u) scalar={dpm1}/{dpt1} array={dpm2}/{dpt2}; rw({rw_t1}u) edit={rw_m1}/{rw_t1} out={rw_o1.strip()}; pt({pt_t1}u) dead_hit=ok live_miss=ok")
