"""Cross-package asks v5 & B0 HIT/MISS regression tests:
xpkg_asks.py <pionc> <empty dir>."""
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
        sys.exit(f"FAIL xpkg_asks build {pkg_dir} ({cache}):\n{done.stdout}{done.stderr}")
    units = {}
    for m in re.finditer(r"^\[cas\] units=(\S+) made=(\d+)/(\d+)", done.stderr, re.M):
        units[m[1]] = (int(m[2]), int(m[3]))
    with open(out, "rb") as f:
        data = f.read()
    run = subprocess.run([out], capture_output=True, text=True)
    if run.returncode:
        sys.exit(f"FAIL xpkg_asks run {out_name}: rc={run.returncode}\n{run.stderr}")
    return data, run.stdout, units, done.stderr


def run_lib_build(pkg_dir, cache, jobs=2):
    cache_dir = os.path.join(TMP, cache)
    seed_ccver(cache_dir)
    env = dict(os.environ, PION_NO_PROVENANCE="1", PION_CAS_TRACE="1", PION_CACHE_DIR=cache_dir)
    out_a = os.path.join(TMP, "up_warm.a")
    cmd = [PIONC, "build", "--release", "--emit-staticlib", out_a, "--jobs", str(jobs), pkg_dir]
    done = subprocess.run(cmd, cwd=TMP, env=env, capture_output=True, text=True)
    if done.returncode:
        sys.exit(f"FAIL xpkg_asks lib build {pkg_dir} ({cache}):\n{done.stdout}{done.stderr}")
    return done.stderr


def write_up(
    priv_extra="",
    unused_body="x + 1",
    unused_sig="x : Int",
    used_sig="a : Int, b : Int = 10",
    used_body="a + b",
    extra_fields="",
    extra_init="",
    vp_fields="x : Int\n  y : Int",
    vp_init="x: 2, y: 3",
    eff_body="if xs.length() > 0 { xs[0] } else { 0 }",
    impl_ret="self.a + 1",
    k_decl="pub let K : Int = 7",
    k_use="K",
    gen_body="x",
    leaf_body="n + 1",
    no_io_line=True,
):
    toml = '[package]\nname = "up"\nversion = "0.1.0"\n'
    if no_io_line:
        toml += '[no_io]\nenabled = true\n'
    write("up/pion.toml", toml)
    write("up/src/types.pion", f"""pub struct Extra {{
  pub pad : Double{extra_fields}
}}
pub struct Held {{
  pub a : Int
  priv ex : Extra
}}
pub val struct VP {{
  {vp_fields}
}}
pub trait Score {{
  fn score(self : Self) -> Int
}}
impl Score for Held {{
  fn score(self : Held) -> Int {{ {impl_ret} }}
}}
pub fn make_held(a : Int) -> Held {{
  let mut k = a
  while k > 100 {{ k = k - 1 }}
  let mut acc = 0
  for i in 0..<k {{ acc = acc + i }}
  if acc < 0 {{ panic("neg") }}
  Held::{{ a, ex: Extra::{{ pad: 1.5{extra_init} }} }}
}}
pub fn make_vp() -> VP {{ VP::{{ {vp_init} }} }}
""")
    write("up/src/api.pion", f"""pub fn used_fn({used_sig}) -> Int {{ {used_body} }}
pub fn unused_fn({unused_sig}) -> Int {{ {unused_body} }}
pub fn eff_fn(xs : Array[Int]) -> Int {{ {eff_body} }}
pub fn gen_fn[T](x : T) -> T {{ {gen_body} }}
pub fn gen_panic[T](x : T, bad : Bool) -> T {{ if bad {{ panic("bad gen") }}; x }}
pub fn leaf_body(n : Int) -> Int {{ {leaf_body} }}
{k_decl}
pub fn use_k() -> Int {{ {k_use} }}
fn priv_helper(n : Int) -> Int {{ n * 2 }}
{priv_extra}
pub fn call_priv(n : Int) -> Int {{ priv_helper(n) }}
""")
    for i in range(PADS):
        write(f"up/src/up_{i:02}.pion", f"pub fn up_{i:02}(n : Int) -> Int {{ n + {i + 1} }}\n")


def write_dn(
    extra_dn="",
    call_used="up::used_fn(4)",
):
    write("dn/pion.toml", '[package]\nname = "dn"\nversion = "0.1.0"\n[dependencies]\nup = { path = "../up" }\n')
    write("dn/src/use_up.pion", f"""import "up"
fn wrap(n : Int) -> Int {{ up::leaf_body(n) }}
pub fn run_up() -> Int {{
  let h = up::make_held(5)
  let vp = up::make_vp()
  let xs = [10, 20]
  let ev = up::eff_fn(xs) + xs[0]
  vp.x + vp.y + {call_used} + ev + h.score() + up::use_k() + up::gen_fn(9) + up::gen_panic(1, false) + up::call_priv(3) + wrap(5)
}}
{extra_dn}
""")
    write("dn/src/main.pion", """import "up"
fn main(w : World) -> Unit {
  let mut s = run_up()
  s = s + dn_00(1)
  io_println(w, s.to_string())
}
""")
    for i in range(PADS):
        write(f"dn/src/dn_{i:02}.pion", f"pub fn dn_{i:02}(n : Int) -> Int {{ n + {i} }}\n")


def check_step(label, expect_dn_made=None, expect_dn_min=None, expect_out=None):
    w_bytes, w_out, w_units, w_log = run_build("dn", "warm", f"w_{label}")
    cold_cache = f"cold_{label}"
    c_bytes, c_out, _, _ = run_build("dn", cold_cache, f"c_{label}", jobs=1)
    shutil.rmtree(os.path.join(TMP, cold_cache), ignore_errors=True)
    if w_bytes != c_bytes:
        sys.exit(f"FAIL xpkg_asks ({label}): warm != cold binary ({len(w_bytes)} vs {len(c_bytes)} B)\n{w_log}")
    if w_out != c_out:
        sys.exit(f"FAIL xpkg_asks ({label}): stdout mismatch {w_out!r} vs {c_out!r}")
    if expect_out is not None and w_out.strip() != expect_out:
        sys.exit(f"FAIL xpkg_asks ({label}): expected stdout {expect_out!r}, got {w_out.strip()!r}")
    dn_made, dn_total = w_units.get("dn", (0, -1))
    if dn_total >= 0 and dn_total < 4:
        sys.exit(f"FAIL xpkg_asks ({label}): expected grouped dn (>=4 units), got {w_units}")
    if expect_dn_made is not None and dn_made != expect_dn_made:
        sys.exit(f"FAIL xpkg_asks ({label}): expected dn made={expect_dn_made}/{dn_total}, got {dn_made}/{dn_total}\n{w_log}")
    if expect_dn_min is not None and dn_made < expect_dn_min:
        sys.exit(f"FAIL xpkg_asks ({label}): expected dn made>={expect_dn_min}/{dn_total}, got {dn_made}/{dn_total}\n{w_log}")
    return dn_made, dn_total


# --- Base: up has [no_io] enabled = true (tests B0 HIT vs MISS on Di/Df/Dm) ---
write_up()
write_dn()
_, b0_total = check_step("base", expect_dn_min=4)

# B0: Force `up` to be MISS (in-memory cr.tc) vs HIT (.pionstub) with identical impls
# Step B0a: change an unreferenced `pub fn` so `up`'s sig/stub hash changes and `dn` misses pkg CAS
# and must reuse all units via asks v5 while `up` is in-memory cr.tc (MISS)
write("up/src/up_89.pion", "pub fn up_89(n : Int) -> Int { n + 90 }\npub fn untouched_pub() -> Int { 1 }\n")
b0_miss_made, b0_total = check_step("b0_miss_to_hit", expect_dn_made=0)

# Step B0b: warm `up` as lib first (so `dn` loads `up` from `.pionstub`, HIT), then verify `dn` is 0/N
write("up/src/up_89.pion", "pub fn up_89(n : Int) -> Int { n + 90 }\npub fn untouched_pub(x : Int = 0) -> Int { x + 2 }\n")
run_lib_build("up", "warm")
b0_hit_made, _ = check_step("b0_hit", expect_dn_made=0)

# B1-spare-1: add private method on `up` struct -> `dn` 0/N
write_up(priv_extra="fn Held::priv_m(self : Held) -> Int { self.a + 100 }\n")
sp1, _ = check_step("b1_priv_method", expect_dn_made=0)

# B1-spare-2: modify unreferenced `pub fn unused_fn` signature & body -> `dn` 0/N
write_up(
    priv_extra="fn Held::priv_m(self : Held) -> Int { self.a + 100 }\n",
    unused_sig="x : Int, y : Int = 5",
    unused_body="x * y + 99",
)
sp2, _ = check_step("b1_unused_pub", expect_dn_made=0)

# B1-spare-3: add Dp-neutral scalar fields (Int, Bool) to heap struct `Extra` held by `Held` -> `dn` 0/N
write_up(
    priv_extra="fn Held::priv_m(self : Held) -> Int { self.a + 100 }\n",
    unused_sig="x : Int, y : Int = 5",
    unused_body="x * y + 99",
    extra_fields="\n  mut rev : Int\n  mut ok : Bool",
    extra_init=", rev: 0, ok: false",
)
sp3, _ = check_step("b1_dp_scalar", expect_dn_made=0)

# B1-hit-1: modify referenced `pub fn used_fn` signature (extra default param) -> `dn` invalidates & matches cold
write_up(
    priv_extra="fn Held::priv_m(self : Held) -> Int { self.a + 100 }\n",
    unused_sig="x : Int, y : Int = 5",
    unused_body="x * y + 99",
    extra_fields="\n  mut rev : Int\n  mut ok : Bool",
    extra_init=", rev: 0, ok: false",
    used_sig="a : Int, b : Int = 10, c : Int = 3",
    used_body="a + b + c",
)
iv1, _ = check_step("b1_used_sig", expect_dn_min=1)

# B1-hit-2: change `eff_fn` cross-package fn_effects (pure read -> mutates array) -> `dn` invalidates & matches cold
write_up(
    priv_extra="fn Held::priv_m(self : Held) -> Int { self.a + 100 }\n",
    unused_sig="x : Int, y : Int = 5",
    unused_body="x * y + 99",
    extra_fields="\n  mut rev : Int\n  mut ok : Bool",
    extra_init=", rev: 0, ok: false",
    used_sig="a : Int, b : Int = 10, c : Int = 3",
    used_body="a + b + c",
    eff_body="if xs.length() > 0 { xs[0] = xs[0] + 5; xs[0] } else { 0 }",
)
iv2, _ = check_step("b1_eff", expect_dn_min=1)

# B1-hit-3: add Array[Int] field to heap struct `Extra` -> `Dp` changes, `dn` invalidates & matches cold
write_up(
    priv_extra="fn Held::priv_m(self : Held) -> Int { self.a + 100 }\n",
    unused_sig="x : Int, y : Int = 5",
    unused_body="x * y + 99",
    extra_fields="\n  mut rev : Int\n  mut ok : Bool\n  tags : Array[Int]",
    extra_init=", rev: 0, ok: false, tags: [1]",
    used_sig="a : Int, b : Int = 10, c : Int = 3",
    used_body="a + b + c",
    eff_body="if xs.length() > 0 { xs[0] = xs[0] + 5; xs[0] } else { 0 }",
)
iv3, _ = check_step("b1_dp_array", expect_dn_min=1)

# B1-hit-4: add Double field to val struct `VP` -> `dn` invalidates & matches cold
write_up(
    priv_extra="fn Held::priv_m(self : Held) -> Int { self.a + 100 }\n",
    unused_sig="x : Int, y : Int = 5",
    unused_body="x * y + 99",
    extra_fields="\n  mut rev : Int\n  mut ok : Bool\n  tags : Array[Int]",
    extra_init=", rev: 0, ok: false, tags: [1]",
    used_sig="a : Int, b : Int = 10, c : Int = 3",
    used_body="a + b + c",
    eff_body="if xs.length() > 0 { xs[0] = xs[0] + 5; xs[0] } else { 0 }",
    vp_fields="x : Int\n  y : Int\n  z : Double",
    vp_init="x: 2, y: 3, z: 4.5",
)
iv4, _ = check_step("b1_vp_double", expect_dn_min=1)

# B1-hit-5: modify `impl Score for Held` -> `dn` invalidates & matches cold
write_up(
    priv_extra="fn Held::priv_m(self : Held) -> Int { self.a + 100 }\n",
    unused_sig="x : Int, y : Int = 5",
    unused_body="x * y + 99",
    extra_fields="\n  mut rev : Int\n  mut ok : Bool\n  tags : Array[Int]",
    extra_init=", rev: 0, ok: false, tags: [1]",
    used_sig="a : Int, b : Int = 10, c : Int = 3",
    used_body="a + b + c",
    eff_body="if xs.length() > 0 { xs[0] = xs[0] + 5; xs[0] } else { 0 }",
    vp_fields="x : Int\n  y : Int\n  z : Double",
    vp_init="x: 2, y: 3, z: 4.5",
    impl_ret="self.a + 10",
)
iv5, _ = check_step("b1_impl", expect_dn_min=1)

# B1-hit-6: change `pub let K` type (Int -> Int64) -> `dn` invalidates & matches cold
write_up(
    priv_extra="fn Held::priv_m(self : Held) -> Int { self.a + 100 }\n",
    unused_sig="x : Int, y : Int = 5",
    unused_body="x * y + 99",
    extra_fields="\n  mut rev : Int\n  mut ok : Bool\n  tags : Array[Int]",
    extra_init=", rev: 0, ok: false, tags: [1]",
    used_sig="a : Int, b : Int = 10, c : Int = 3",
    used_body="a + b + c",
    eff_body="if xs.length() > 0 { xs[0] = xs[0] + 5; xs[0] } else { 0 }",
    vp_fields="x : Int\n  y : Int\n  z : Double",
    vp_init="x: 2, y: 3, z: 4.5",
    impl_ret="self.a + 10",
    k_decl="pub let K : Int64 = 12L",
    k_use="K.to_int()",
)
iv6, _ = check_step("b1_const", expect_dn_min=1)

# B1-hit-7: change generic `pub fn gen_fn[T]` body -> `dn` invalidates & matches cold
write_up(
    priv_extra="fn Held::priv_m(self : Held) -> Int { self.a + 100 }\n",
    unused_sig="x : Int, y : Int = 5",
    unused_body="x * y + 99",
    extra_fields="\n  mut rev : Int\n  mut ok : Bool\n  tags : Array[Int]",
    extra_init=", rev: 0, ok: false, tags: [1]",
    used_sig="a : Int, b : Int = 10, c : Int = 3",
    used_body="a + b + c",
    eff_body="if xs.length() > 0 { xs[0] = xs[0] + 5; xs[0] } else { 0 }",
    vp_fields="x : Int\n  y : Int\n  z : Double",
    vp_init="x: 2, y: 3, z: 4.5",
    impl_ret="self.a + 10",
    k_decl="pub let K : Int64 = 12L",
    k_use="K.to_int()",
    gen_body="let y = x; y",
)
iv7, _ = check_step("b1_gen_body", expect_dn_min=1)

# B1-hit-8: change inlineable cross-package `pub fn leaf_body(n)` body (same sig & feff)
# called through local inlined helper `wrap(n)` -> `dn` must invalidate & match cold
write_up(
    priv_extra="fn Held::priv_m(self : Held) -> Int { self.a + 100 }\n",
    unused_sig="x : Int, y : Int = 5",
    unused_body="x * y + 99",
    extra_fields="\n  mut rev : Int\n  mut ok : Bool\n  tags : Array[Int]",
    extra_init=", rev: 0, ok: false, tags: [1]",
    used_sig="a : Int, b : Int = 10, c : Int = 3",
    used_body="a + b + c",
    eff_body="if xs.length() > 0 { xs[0] = xs[0] + 5; xs[0] } else { 0 }",
    vp_fields="x : Int\n  y : Int\n  z : Double",
    vp_init="x: 2, y: 3, z: 4.5",
    impl_ret="self.a + 10",
    k_decl="pub let K : Int64 = 12L",
    k_use="K.to_int()",
    gen_body="let y = x; y",
    leaf_body="n + 2",
)
iv8, _ = check_step("b1_leaf_body", expect_dn_min=1)

print(
    f"PASS xpkg_asks: dn({b0_total}u) b0_miss_to_hit={b0_miss_made}/{b0_total} b0_hit={b0_hit_made}/{b0_total} "
    f"spare=({sp1},{sp2},{sp3})/{b0_total} inv=({iv1},{iv2},{iv3},{iv4},{iv5},{iv6},{iv7},{iv8})/{b0_total}"
)


def run_debug(args, cwd, cache, expect_ok=True):
    cache_dir = os.path.join(TMP, cache)
    seed_ccver(cache_dir)
    env = dict(
        os.environ,
        PION_NO_PROVENANCE="1",
        PION_CAS_TRACE="1",
        PION_NO_TEST_CACHE="1",
        PION_CACHE_DIR=cache_dir,
    )
    done = subprocess.run([PIONC, *args], cwd=cwd, env=env, capture_output=True, text=True)
    if expect_ok and done.returncode:
        sys.exit(f"FAIL xpkg_asks debug {args} ({cache}):\n{done.stdout}{done.stderr}")
    return done


def pad_fn(idx, lines=200):
    body = "\n".join(f"  acc = acc + {k % 7}" for k in range(lines))
    return f"pub fn pad_{idx:03}(x : Int) -> Int {{\n  let mut acc = x + {idx}\n{body}\n  acc\n}}\n"


# --- Debug hot-CAS regression 1: cross-pkg method appends trailing default param ---
# Non-inlined method on a val struct returning Result[Option[Int64], String],
# called without closure args from untouched DTest and DFn slices in debug mode.
def write_dbg_xpkg_def(with_opt, def_val):
    sig_g = ", extra_cb~ : Option[() -> Bool] = None" if with_opt else ""
    chk_g = '  match extra_cb { Some(g) => if !g() { return Err("blk") }; None => () }\n' if with_opt else ""
    write("dbg_up/pion.toml", '[package]\nname = "dbg_up"\nversion = "0.1.0"\n')
    write(
        "dbg_up/src/api.pion",
        f"""pub val struct Box {{
  pub base : Int64
}}
pub fn Box::fetch(self : Box, a : Int64, b : Int64, c : Int64{sig_g}) -> Result[Option[Int64], String] {{
{chk_g}  let mut acc = self.base + a + b + c
  let mut i = 0L
  while i < 4L {{ acc = acc + i; i = i + 1L }}
  Ok(Some(acc))
}}
pub fn add_def(a : Int64, b : Int64 = {def_val}L) -> Int64 {{
  let mut acc = a + b
  let mut i = 0L
  while i < 4L {{ acc = acc + i; i = i + 1L }}
  acc
}}
""",
    )
    write(
        "dbg_dn/pion.toml",
        '[package]\nname = "dbg_dn"\nversion = "0.1.0"\n[dependencies]\ndbg_up = { path = "../dbg_up" }\n',
    )
    write(
        "dbg_dn/src/t_fetch.pion",
        """import "dbg_up"
test "fetch_default" {
  let s = dbg_up::Box::{ base: 1L }
  match s.fetch(1L, 2L, 3L) {
    Ok(Some(r)) => if r != 13L { panic("fetch:" + r.to_string()) }
    _ => panic("bad")
  }
}
""",
    )
    write(
        "dbg_dn/src/def_call.pion",
        """import "dbg_up"
pub fn call_def() -> Int64 { dbg_up::add_def(5L) }
pub fn call_fetch() -> Int64 {
  let s = dbg_up::Box::{ base: 1L }
  match s.fetch(1L, 2L, 3L) { Ok(Some(r)) => r; _ => -1L }
}
""",
    )
    for i in range(20):
        write(f"dbg_dn/src/pad_{i:02}.pion", pad_fn(i, 40))
    write(
        "dbg_dn/src/z_main.pion",
        'fn main(w : World) -> Unit { io_println(w, call_fetch().to_string() + ":" + call_def().to_string()) }\n',
    )


write_dbg_xpkg_def(False, 10)
run_debug(["test", "dbg_dn"], TMP, "dbg_warm")
run_debug(["build", "-o", "dbg_b1", "dbg_dn"], TMP, "dbg_warm")

# Debug regression 1a + 2: append trailing default Option[() -> Bool] = None AND change default expr 10 -> 20
write_dbg_xpkg_def(True, 20)
dt2 = run_debug(["test", "dbg_dn"], TMP, "dbg_warm")
if "1 passed; 0 failed" not in dt2.stdout:
    sys.exit(f"FAIL xpkg_asks debug test after default-arg change:\n{dt2.stdout}{dt2.stderr}")
run_debug(["build", "-o", "dbg_bw", "dbg_dn"], TMP, "dbg_warm")
run_debug(["build", "-o", "dbg_bc", "dbg_dn"], TMP, "dbg_cold")
shutil.rmtree(os.path.join(TMP, "dbg_cold"), ignore_errors=True)
with open(os.path.join(TMP, "dbg_bw"), "rb") as fw, open(os.path.join(TMP, "dbg_bc"), "rb") as fc:
    if fw.read() != fc.read():
        sys.exit("FAIL xpkg_asks debug warm != cold after default-arg change")
drun = subprocess.run([os.path.join(TMP, "dbg_bw")], capture_output=True, text=True)
if drun.returncode != 0 or drun.stdout.strip() != "13:31":
    sys.exit(f"FAIL xpkg_asks debug run mismatch: rc={drun.returncode} out={drun.stdout!r} err={drun.stderr!r}")

# --- Debug hot-CAS regression 1b: isolated DTest unit calling ONLY Box::fetch ---
def write_dbg_only_test(with_opt):
    sig_g = ", extra_cb~ : Option[() -> Bool] = None" if with_opt else ""
    chk_g = '  match extra_cb { Some(g) => if !g() { return Err("blk") }; None => () }\n' if with_opt else ""
    write("dbgt_up/pion.toml", '[package]\nname = "dbgt_up"\nversion = "0.1.0"\n')
    write(
        "dbgt_up/src/api.pion",
        f"""pub val struct Box {{
  pub base : Int64
}}
pub fn Box::fetch(self : Box, a : Int64, b : Int64, c : Int64{sig_g}) -> Result[Option[Int64], String] {{
{chk_g}  let mut acc = self.base + a + b + c
  let mut i = 0L
  while i < 4L {{ acc = acc + i; i = i + 1L }}
  Ok(Some(acc))
}}
""",
    )
    write(
        "dbgt_dn/pion.toml",
        '[package]\nname = "dbgt_dn"\nversion = "0.1.0"\n[dependencies]\ndbgt_up = { path = "../dbgt_up" }\n',
    )
    write(
        "dbgt_dn/src/t_only.pion",
        """import "dbgt_up"
test "only_fetch" {
  let s = dbgt_up::Box::{ base: 1L }
  match s.fetch(1L, 2L, 3L) {
    Ok(Some(r)) => if r != 13L { panic("fetch:" + r.to_string()) }
    _ => panic("bad")
  }
}
""",
    )
    for i in range(25):
        write(f"dbgt_dn/src/pad_{i:02}.pion", pad_fn(i, 60))
    write("dbgt_dn/src/z_main.pion", 'fn main(w : World) -> Unit { io_println(w, "ok") }\n')


write_dbg_only_test(False)
run_debug(["test", "dbgt_dn"], TMP, "dbgt_warm")
write_dbg_only_test(True)
dt_only = run_debug(["test", "dbgt_dn"], TMP, "dbgt_warm")
if "1 passed; 0 failed" not in dt_only.stdout:
    sys.exit(f"FAIL xpkg_asks isolated DTest debug hot-CAS:\n{dt_only.stdout}{dt_only.stderr}")

# --- Debug hot-CAS regression 3: same-pkg large-slice method appends default param ---
def write_dbg_slice(with_opt):
    sig_g = ", extra_cb~ : Option[() -> Bool] = None" if with_opt else ""
    chk_g = '  match extra_cb { Some(g) => if !g() { return Err("blk") }; None => () }\n' if with_opt else ""
    write("dbgs/pion.toml", '[package]\nname = "dbgs"\nversion = "0.1.0"\n')
    write(
        "dbgs/src/aa_def.pion",
        f"""pub val struct SBox {{
  pub base : Int64
}}
pub fn SBox::fetch(self : SBox, a : Int64, b : Int64, c : Int64{sig_g}) -> Result[Option[Int64], String] {{
{chk_g}  let mut acc = self.base + a + b + c
  let mut i = 0L
  while i < 4L {{ acc = acc + i; i = i + 1L }}
  Ok(Some(acc))
}}
""",
    )
    parts = [
        """pub fn s0_call() -> Int64 {
  let s = SBox::{ base: 1L }
  match s.fetch(1L, 2L, 3L) { Ok(Some(r)) => r; _ => -1L }
}"""
    ]
    for i in range(45):
        parts.append(pad_fn(i, 200))
    parts.append(
        """pub fn late_call() -> Int64 {
  let s = SBox::{ base: 2L }
  match s.fetch(1L, 2L, 3L) { Ok(Some(r)) => r; _ => -1L }
}
test "late_fetch" {
  let s = SBox::{ base: 2L }
  match s.fetch(1L, 2L, 3L) {
    Ok(Some(r)) => if r != 14L { panic("late:" + r.to_string()) }
    _ => panic("bad")
  }
}"""
    )
    write("dbgs/src/big.pion", "\n".join(parts) + "\n")
    for i in range(18):
        write(f"dbgs/src/p_{i:02}.pion", f"pub fn p_{i:02}(x : Int) -> Int {{ x + {i} }}\n")
    write(
        "dbgs/src/z_main.pion",
        'fn main(w : World) -> Unit { io_println(w, s0_call().to_string() + ":" + late_call().to_string()) }\n',
    )


write_dbg_slice(False)
ds1 = run_debug(["build", "-o", "dbgs_b1", "dbgs"], TMP, "dbgs_warm")
if "slices=dbgs." not in ds1.stderr:
    sys.exit(f"FAIL xpkg_asks expected sliced unit in dbgs:\n{ds1.stderr}")
run_debug(["test", "dbgs"], TMP, "dbgs_warm")
write_dbg_slice(True)
ds2 = run_debug(["build", "-o", "dbgs_bw", "dbgs"], TMP, "dbgs_warm")
run_debug(["build", "-o", "dbgs_bc", "dbgs"], TMP, "dbgs_cold")
shutil.rmtree(os.path.join(TMP, "dbgs_cold"), ignore_errors=True)
with open(os.path.join(TMP, "dbgs_bw"), "rb") as fw, open(os.path.join(TMP, "dbgs_bc"), "rb") as fc:
    if fw.read() != fc.read():
        sys.exit("FAIL xpkg_asks sliced debug warm != cold")
dsrun = subprocess.run([os.path.join(TMP, "dbgs_bw")], capture_output=True, text=True)
if dsrun.returncode != 0 or dsrun.stdout.strip() != "13:14":
    sys.exit(f"FAIL xpkg_asks sliced debug run mismatch: rc={dsrun.returncode} out={dsrun.stdout!r}")
dst = run_debug(["test", "dbgs"], TMP, "dbgs_warm")
if "1 passed; 0 failed" not in dst.stdout:
    sys.exit(f"FAIL xpkg_asks sliced debug test:\n{dst.stdout}{dst.stderr}")

# --- Debug hot-CAS regression 4: c_fn_ptr extern "C" changes c_symbol ---
def write_cfp(sym):
    write("cfp_up/pion.toml", '[package]\nname = "cfp_up"\nversion = "0.1.0"\n[link]\nc_sources = ["s.c"]\n')
    write("cfp_up/s.c", "#include <stdint.h>\nint64_t cfp_a(void) { return 11; }\nint64_t cfp_b(void) { return 22; }\n")
    write("cfp_up/src/ext.pion", f'pub extern "C" fn target() -> Int64 = "{sym}"\n')
    write(
        "cfp_dn/pion.toml",
        '[package]\nname = "cfp_dn"\nversion = "0.1.0"\n[dependencies]\ncfp_up = { path = "../cfp_up" }\n',
    )
    write(
        "cfp_dn/src/use.pion",
        'import "cfp_up"\npub fn get_addr() -> Int64 { ptr_addr(unsafe { c_fn_ptr(cfp_up::target) }) }\n',
    )
    for i in range(25):
        write(f"cfp_dn/src/pad_{i:02}.pion", pad_fn(i, 60))
    write("cfp_dn/src/z_main.pion", 'fn main(w : World) -> Unit { io_println(w, get_addr().to_string()) }\n')


write_cfp("cfp_a")
run_debug(["build", "-o", "cfp_b1", "cfp_dn"], TMP, "cfp_warm")
write_cfp("cfp_b")
run_debug(["build", "-o", "cfp_bw", "cfp_dn"], TMP, "cfp_warm")
run_debug(["build", "-o", "cfp_bc", "cfp_dn"], TMP, "cfp_cold")
shutil.rmtree(os.path.join(TMP, "cfp_cold"), ignore_errors=True)
with open(os.path.join(TMP, "cfp_bw"), "rb") as fw, open(os.path.join(TMP, "cfp_bc"), "rb") as fc:
    if fw.read() != fc.read():
        sys.exit("FAIL xpkg_asks c_fn_ptr warm != cold after c_symbol change")

print("PASS xpkg_asks_debug: xpkg_def + isolated_dtest + same_pkg_slice + c_fn_ptr")
