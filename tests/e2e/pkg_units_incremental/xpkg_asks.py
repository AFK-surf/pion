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
