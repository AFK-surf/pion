#!/bin/sh
# End-to-end tests for per-package `used_ext_simd` CAS keying (`K0` / `K_ext` / `K_scalar`):
#   1. SIMD-free packages share `K0` (100% HIT, byte-identical `.o`) across
#      `--release --emit-staticlib` <-> `--release`, debug `--emit-staticlib` <-> `build`,
#      `PION_RT_SIMD_LIB=0 --release --emit-staticlib`, and `pionc test --release`.
#   2. Direct SIMD packages share `K_ext` between default `--emit-staticlib` (embedding
#      `libpionrt_simd.a` members with 0 unresolved `pion_simd_*`) and linked `-o`, while
#      never sharing `K0` with `PION_RT_SIMD_LIB=0` (`K_ext != K_scalar`).
#   3. Cross-package generic monomorphizations calling `simd_*` route the emitting
#      package to `K_ext` / `K_scalar` with zero cross-mode false hits and zero
#      unresolved `pion_simd_*` in `--emit-staticlib`.
#   4. Sliced (`SLICE_QBE`, >16 files) packages where only 1 slice calls `simd_*`
#      aggregate `used_ext_simd` across slices for `--jobs 1`, `--jobs 4` (spawn),
#      and `--jobs 4` (fork).
#   5. Remote CAS probes `K0` before `K_mode` and never uploads SIMD packages to `K0`.
# Usage: sh tests/e2e/extsimd_pkg_cas/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

python3 -SI - "$PIONC" <<'PY'
import http.server
import os
import re
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

compiler = Path(sys.argv[1]).resolve()


def write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def base_env() -> dict[str, str]:
    env = dict(os.environ, PION_CAS_TRACE="1", PION_TRACE_CAS="1")
    for k in (
        "PION_CACHE_DIR",
        "PION_REMOTE_CAS_URL",
        "PION_REMOTE_CAS_TOKEN",
        "PION_REMOTE_CAS_READONLY",
        "PION_REMOTE_CAS_TIMEOUT_MS",
        "PION_NO_TEST_CACHE",
        "PION_VERIFY_MONO_CANON",
        "PION_KEEP_NATIVE_SSA",
        "PION_NO_FORK_EMIT",
        "PION_WS_PAR_MIN_PKG_BYTES",
        "PION_WS_PAR_MAX_ANC_BYTES",
    ):
        env.pop(k, None)
    return env


def run_cmd(cache_dir: Path, *args: str, **extra_env: str) -> str:
    env = base_env()
    env["PION_CACHE_DIR"] = str(cache_dir)
    env.update(extra_env)
    res = subprocess.run(
        [str(compiler), *args],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    if res.returncode != 0:
        sys.stderr.write(f"CMD FAILED: {args}\n{res.stdout}\n")
        raise AssertionError(f"command exited {res.returncode}: {args}")
    return res.stdout


def pkg_rows(log: str) -> dict[str, tuple[str, str]]:
    return {p: (s, k) for p, s, k in re.findall(r"pkg=(\w+) (HIT|MISS) key=(\w+)", log)}


def pkg_obj_files(cache_dir: Path, key: str) -> list[Path]:
    obj_dir = cache_dir / "obj"
    chunks_lists = list(obj_dir.glob(f"{key}*.objs"))
    if chunks_lists:
        out: list[Path] = []
        for ln in chunks_lists[0].read_text(encoding="utf-8").splitlines():
            p = ln.strip()
            if not p or p.startswith("objs-v2\t") or p.startswith("objs-v1\t"):
                continue
            ck = p.split("\t")[0]
            out.append(obj_dir / (ck if ck.endswith(".o") else f"{ck}.o"))
        assert out, f"empty .objs manifest for key={key}: {chunks_lists[0]}"
        return out
    direct = list(obj_dir.glob(f"{key}*.o"))
    assert direct, f"no cached .o or .objs for key={key} in {obj_dir}"
    return direct


def nm_undef_pion_simd(path: Path) -> tuple[set[str], set[str]]:
    res = subprocess.run(["nm", str(path)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if res.returncode != 0:
        raise AssertionError(f"nm failed on {path}: {res.stderr}")
    undef: set[str] = set()
    defined: set[str] = set()
    for line in res.stdout.splitlines():
        parts = line.strip().split()
        if len(parts) < 2:
            continue
        sym_type = parts[-2]
        sym = parts[-1]
        if sym.startswith("_pion_simd_"):
            sym = sym[1:]
        if not sym.startswith("pion_simd_"):
            continue
        if sym_type == "U":
            undef.add(sym)
        elif sym_type not in (":",):
            defined.add(sym)
    return undef, defined


def objs_undef_pion_simd(paths: list[Path]) -> set[str]:
    undef: set[str] = set()
    defined: set[str] = set()
    for p in paths:
        u, d = nm_undef_pion_simd(p)
        undef |= u
        defined |= d
    return undef - defined


class CasServerState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.store: dict[str, bytes] = {}
        self.gets: list[tuple[str, int]] = []
        self.puts: list[tuple[str, int]] = []

    def reset(self) -> None:
        with self.lock:
            self.gets.clear()
            self.puts.clear()


def start_cas_server(state: CasServerState):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args) -> None:
            return

        def do_GET(self) -> None:
            with state.lock:
                data = state.store.get(self.path)
            if data is None:
                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()
                with state.lock:
                    state.gets.append((self.path, 404))
            else:
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                with state.lock:
                    state.gets.append((self.path, 200))

        def do_PUT(self) -> None:
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length) if length > 0 else b""
            with state.lock:
                state.store[self.path] = body
                state.puts.append((self.path, 200))
            self.send_response(200)
            self.send_header("Content-Length", "0")
            self.end_headers()

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = srv.server_address[1]
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    return srv, f"http://127.0.0.1:{port}"


def key_from_path(path: str) -> str:
    return Path(path).name.split(".")[0]


def sig_keys(cache_dir: Path) -> set[str]:
    sig_dir = cache_dir / "sig"
    if not sig_dir.is_dir():
        return set()
    return {p.name[:-len(".pionsig")] for p in sig_dir.glob("*.pionsig")}


def assert_no_k0_artifacts(cache_dir: Path, k0_prefix: str) -> None:
    for sub in ("obj", "sig", "ssa"):
        d = cache_dir / sub
        if not d.is_dir():
            continue
        bad = [p.name for p in d.iterdir() if p.name.startswith(k0_prefix)]
        assert not bad, f"K0 prefix {k0_prefix} leaked into {sub}/: {bad}"


with tempfile.TemporaryDirectory() as tmp:
    d = Path(tmp)

    # ------------------------------------------------------------------
    # Workspace 1: pure_lib + simd_direct + simd_app + pure_test
    # ------------------------------------------------------------------
    ws1 = d / "ws1"
    write(ws1 / "pure_lib/pion.toml", '[package]\nname = "pure_lib"\nversion = "0.1.0"\n')
    write(ws1 / "pure_lib/main.pion", "pub fn add_base(x : Int) -> Int { x + 40 }\n")

    write(ws1 / "simd_direct/pion.toml", '[package]\nname = "simd_direct"\nversion = "0.1.0"\n')
    write(
        ws1 / "simd_direct/main.pion",
        'pub fn find_nl(s : String) -> Int { simd_find_byte_str(s, 0, s.length(), 10) }\n',
    )

    write(
        ws1 / "simd_app/pion.toml",
        '[package]\nname = "simd_app"\nversion = "0.1.0"\n\n[dependencies]\npure_lib = { path = "../pure_lib" }\nsimd_direct = { path = "../simd_direct" }\n',
    )
    write(
        ws1 / "simd_app/main.pion",
        '''import "pure_lib"
import "simd_direct"
pub fn main(w : World) -> Int {
  let n = pure_lib::add_base(2) + simd_direct::find_nl("ab\\ncd")
  io_println(w, "v=" + n.to_string())
  if n == 44 { 0 } else { 1 }
}
''',
    )

    write(
        ws1 / "pure_test/pion.toml",
        '[package]\nname = "pure_test"\nversion = "0.1.0"\n\n[dependencies]\npure_lib = { path = "../pure_lib" }\n',
    )
    write(
        ws1 / "pure_test/main.pion",
        '''import "pure_lib"
test "pure_lib shared K0" {
  if pure_lib::add_base(2) != 42 { panic("unexpected pure_lib result") }
}
''',
    )

    print("=== Case 1 & 2: pure_lib K0 + simd_direct K_scalar/K_ext ===")
    for order in ("lib_first", "bin_first"):
        cas = d / f"cas_w1_{order}"
        lib_a = d / f"w1_{order}.a"
        lib_sc_a = d / f"w1_{order}_sc.a"
        bin_p = d / f"w1_{order}"
        if order == "lib_first":
            l1 = run_cmd(cas, "build", "--release", "--emit-staticlib", str(lib_a), str(ws1 / "simd_app"))
            keys1 = sig_keys(cas)
            r1 = pkg_rows(l1)
            lb = run_cmd(cas, "build", "--release", "-o", str(bin_p), str(ws1 / "simd_app"))
            rb = pkg_rows(lb)
            assert all(v[0] == "HIT" for v in rb.values()), (order, r1, rb)
            assert sig_keys(cas) == keys1, (order, keys1, sig_keys(cas))
            l2 = run_cmd(cas, "build", "--release", "--emit-staticlib", str(lib_sc_a), str(ws1 / "simd_app"), PION_RT_SIMD_LIB="0")
            keys2 = sig_keys(cas) - keys1
            r2 = pkg_rows(l2)
            r_sc, r_bin = r2, rb
            assert len(keys1) == 3 and len(keys2) == 1, (order, keys1, keys2)
            k_ext = (keys1 - {k for k in keys1 if k.startswith(r2["pure_lib"][1]) or k.startswith(r2["simd_app"][1])}).pop()
            k_scalar = next(iter(keys2))
        else:
            l1 = run_cmd(cas, "build", "--release", "-o", str(bin_p), str(ws1 / "simd_app"))
            keys1 = sig_keys(cas)
            r1 = pkg_rows(l1)
            le = run_cmd(cas, "build", "--release", "--emit-staticlib", str(lib_a), str(ws1 / "simd_app"))
            re_ext = pkg_rows(le)
            assert all(v[0] == "HIT" for v in re_ext.values()), (order, r1, re_ext)
            assert sig_keys(cas) == keys1, (order, keys1, sig_keys(cas))
            l2 = run_cmd(cas, "build", "--release", "--emit-staticlib", str(lib_sc_a), str(ws1 / "simd_app"), PION_RT_SIMD_LIB="0")
            keys2 = sig_keys(cas) - keys1
            r2 = pkg_rows(l2)
            r_bin, r_sc = r1, r2
            assert len(keys1) == 3 and len(keys2) == 1, (order, keys1, keys2)
            k_ext = (keys1 - {k for k in keys1 if k.startswith(r2["pure_lib"][1]) or k.startswith(r2["simd_app"][1])}).pop()
            k_scalar = next(iter(keys2))

        assert [r1[p][0] for p in ("pure_lib", "simd_direct", "simd_app")] == ["MISS"] * 3, (order, r1)
        assert r2["pure_lib"] == ("HIT", r1["pure_lib"][1]), (order, r1, r2)
        assert r2["simd_app"] == ("HIT", r1["simd_app"][1]), (order, r1, r2)
        assert r2["simd_direct"][0] == "MISS", (order, r1, r2)
        # MISS logs report the probed K0 prefix; verify K0 itself was never written.
        k0_simd_pre = r1["simd_direct"][1]
        assert r2["simd_direct"][1] == k0_simd_pre, (order, r1, r2)
        assert k_scalar != k_ext and not k_scalar.startswith(k0_simd_pre) and not k_ext.startswith(k0_simd_pre)
        assert_no_k0_artifacts(cas, k0_simd_pre)

        pure_lib_o = pkg_obj_files(cas, r_sc["pure_lib"][1])
        pure_bin_o = pkg_obj_files(cas, r_bin["pure_lib"][1])
        assert [p.read_bytes() for p in pure_lib_o] == [p.read_bytes() for p in pure_bin_o]
        assert not objs_undef_pion_simd(pure_lib_o)
        assert not objs_undef_pion_simd(pkg_obj_files(cas, r_sc["simd_app"][1]))

        scalar_o = pkg_obj_files(cas, k_scalar)
        ext_o = pkg_obj_files(cas, k_ext)
        assert not objs_undef_pion_simd(scalar_o), f"scalar .o must be self-contained: {scalar_o}"
        assert "pion_simd_find_byte_str" in objs_undef_pion_simd(ext_o), (
            f"linked .o must reference external pion_simd_find_byte_str: {ext_o}"
        )
        u_a, d_a = nm_undef_pion_simd(lib_a)
        assert not (u_a - d_a) and "pion_simd_find_byte_str" in d_a, f"--emit-staticlib SIMD archive wrong symbols: {u_a} / {d_a}"
        u_sc, d_sc = nm_undef_pion_simd(lib_sc_a)
        assert not (u_sc - d_sc) and not u_sc, f"PION_RT_SIMD_LIB=0 archive leaked undefined pion_simd_*: {u_sc} / {d_sc}"

        out = subprocess.check_output([str(bin_p)], text=True).strip()
        assert out == "v=44", out

        # Exactly 1 sig each for pure_lib and simd_app, 2 for simd_direct (never K0).
        sigs = list((cas / "sig").glob("*.pionsig"))
        assert len(sigs) == 4, f"expected 4 .pionsig files, got {[p.name for p in sigs]}"

        if order == "lib_first":
            lt = run_cmd(cas, "test", "--release", str(ws1 / "pure_test"))
            rt = pkg_rows(lt)
            assert rt.get("pure_lib") == ("HIT", r_sc["pure_lib"][1]), f"test --release missed K0 for pure_lib: {rt} vs {r_sc}\n{lt}"

    # Debug mode K0 reuse
    cas_dbg = d / "cas_w1_dbg"
    lib_dbg = d / "w1_dbg.a"
    lib_dbg_sc = d / "w1_dbg_sc.a"
    bin_dbg = d / "w1_dbg"
    ld1 = run_cmd(cas_dbg, "build", "--emit-staticlib", str(lib_dbg), str(ws1 / "simd_app"))
    dkeys1 = sig_keys(cas_dbg)
    lde = run_cmd(cas_dbg, "build", "-o", str(bin_dbg), str(ws1 / "simd_app"))
    assert all(v[0] == "HIT" for v in pkg_rows(lde).values()), lde
    assert sig_keys(cas_dbg) == dkeys1
    ld2 = run_cmd(cas_dbg, "build", "--emit-staticlib", str(lib_dbg_sc), str(ws1 / "simd_app"), PION_RT_SIMD_LIB="0")
    dkeys2 = sig_keys(cas_dbg) - dkeys1
    rd1, rd2 = pkg_rows(ld1), pkg_rows(ld2)
    assert rd2["pure_lib"] == ("HIT", rd1["pure_lib"][1]), (rd1, rd2)
    assert rd2["simd_app"] == ("HIT", rd1["simd_app"][1]), (rd1, rd2)
    assert rd2["simd_direct"][0] == "MISS" and len(dkeys1) == 3 and len(dkeys2) == 1, (rd1, rd2, dkeys1, dkeys2)
    assert_no_k0_artifacts(cas_dbg, rd1["simd_direct"][1])
    u_dbg, d_dbg = nm_undef_pion_simd(lib_dbg)
    assert not (u_dbg - d_dbg) and "pion_simd_find_byte_str" in d_dbg
    assert not nm_undef_pion_simd(lib_dbg_sc)[0]
    assert subprocess.check_output([str(bin_dbg)], text=True).strip() == "v=44"
    print("OK Case 1 & 2 (release both orders, debug, test --release)")

    # ------------------------------------------------------------------
    # Workspace 2: cross-package generic monomorphization calling simd_*
    # ------------------------------------------------------------------
    print("=== Case 3: cross-package generic mono ===")
    ws2 = d / "ws2"
    write(ws2 / "simd_gen/pion.toml", '[package]\nname = "simd_gen"\nversion = "0.1.0"\n')
    write(
        ws2 / "simd_gen/main.pion",
        '''pub fn wrap_find[T](tag : T, s : String, b : Int) -> Int {
  let _ = tag
  simd_find_byte_str(s, 0, s.length(), b)
}
''',
    )
    write(
        ws2 / "gen_app/pion.toml",
        '[package]\nname = "gen_app"\nversion = "0.1.0"\n\n[dependencies]\nsimd_gen = { path = "../simd_gen" }\n',
    )
    write(
        ws2 / "gen_app/main.pion",
        '''import "simd_gen"
pub fn main(w : World) -> Int {
  let idx = simd_gen::wrap_find(7, "xyz\\nw", 10)
  io_println(w, "idx=" + idx.to_string())
  if idx == 3 { 0 } else { 1 }
}
''',
    )
    cas_g = d / "cas_w2"
    lib_g = d / "w2.a"
    lib_g_sc = d / "w2_sc.a"
    bin_g = d / "w2"
    lg1 = run_cmd(cas_g, "build", "--release", "--emit-staticlib", str(lib_g), str(ws2 / "gen_app"))
    gkeys1 = sig_keys(cas_g)
    lge = run_cmd(cas_g, "build", "--release", "-o", str(bin_g), str(ws2 / "gen_app"))
    assert all(v[0] == "HIT" for v in pkg_rows(lge).values()), lge
    assert sig_keys(cas_g) == gkeys1
    lg2 = run_cmd(cas_g, "build", "--release", "--emit-staticlib", str(lib_g_sc), str(ws2 / "gen_app"), PION_RT_SIMD_LIB="0")
    gkeys2 = sig_keys(cas_g) - gkeys1
    rg1, rg2 = pkg_rows(lg1), pkg_rows(lg2)
    assert len(gkeys1) == 2 and len(gkeys2) >= 1, (rg1, rg2, gkeys1, gkeys2)
    hit_pres = {rg2[p][1] for p in ("simd_gen", "gen_app") if rg2[p][0] == "HIT"}
    ext_new = {k for k in gkeys1 if not any(k.startswith(h) for h in hit_pres)}
    for k in gkeys2:
        assert not objs_undef_pion_simd(pkg_obj_files(cas_g, k)), f"scalar .o {k} leaked pion_simd_*"
    ext_emitters = [k for k in ext_new if "pion_simd_find_byte_str" in objs_undef_pion_simd(pkg_obj_files(cas_g, k))]
    assert ext_emitters, f"expected at least one new linked .o to emit pion_simd_find_byte_str: {ext_new}"
    assert len(ext_new) == len(gkeys2), (rg1, rg2, gkeys1, gkeys2)
    for p in ("simd_gen", "gen_app"):
        if rg2[p][0] == "MISS":
            assert_no_k0_artifacts(cas_g, rg1[p][1])
    u_g, d_g = nm_undef_pion_simd(lib_g)
    assert not (u_g - d_g) and "pion_simd_find_byte_str" in d_g, f"generic mono --emit-staticlib archive wrong symbols: {u_g} / {d_g}"
    assert not nm_undef_pion_simd(lib_g_sc)[0], "generic mono PION_RT_SIMD_LIB=0 archive leaked pion_simd_*"
    assert subprocess.check_output([str(bin_g)], text=True).strip() == "idx=3"
    emitters = [p for p in ("simd_gen", "gen_app") if rg2[p][0] == "MISS"]
    print(f"OK Case 3 (mono emitters={emitters}, rg2={rg2}, ext_emitters={len(ext_emitters)})")

    # ------------------------------------------------------------------
    # Workspace 3: sliced package (52 files, only f51 calls simd_*)
    # ------------------------------------------------------------------
    print("=== Case 4: sliced package (1 SIMD slice) ===")
    ws3 = d / "ws3"
    write(ws3 / "pure_side/pion.toml", '[package]\nname = "pure_side"\nversion = "0.1.0"\n')
    write(ws3 / "pure_side/main.pion", 'pub fn one() -> Int { 1 }\n//' + 'z' * 2048 + '\n')

    write(ws3 / "sliced_simd/pion.toml", '[package]\nname = "sliced_simd"\nversion = "0.1.0"\n')
    for i in range(52):
        if i == 51:
            write(ws3 / "sliced_simd" / f"f{i:02d}.pion", 'pub fn f51(s : String) -> Int { simd_find_byte_str(s, 0, s.length(), 10) }\n')
        else:
            write(ws3 / "sliced_simd" / f"f{i:02d}.pion", f"pub fn f{i:02d}(x : Int) -> Int {{ x + {i} }}\n")

    write(
        ws3 / "sliced_app/pion.toml",
        '[package]\nname = "sliced_app"\nversion = "0.1.0"\n\n[dependencies]\npure_side = { path = "../pure_side" }\nsliced_simd = { path = "../sliced_simd" }\n',
    )
    calls = " + ".join(f"sliced_simd::f{i:02d}(0)" for i in range(51))
    write(
        ws3 / "sliced_app/main.pion",
        f'''import "pure_side"
import "sliced_simd"
pub fn main(w : World) -> Int {{
  let v = {calls} + sliced_simd::f51("a\\nb") + pure_side::one()
  io_println(w, "sv=" + v.to_string())
  if v == 1277 {{ 0 }} else {{ 1 }}
}}
''',
    )
    for mode, extra in (
        ("serial", {"jobs": "1", "env": {}}),
        ("spawn", {"jobs": "4", "env": {"PION_NO_FORK_EMIT": "1", "PION_WS_PAR_MIN_PKG_BYTES": "1"}}),
        ("fork", {"jobs": "4", "env": {}}),
    ):
        cas_s = d / f"cas_w3_{mode}"
        lib_s = d / f"w3_{mode}.a"
        lib_s_sc = d / f"w3_{mode}_sc.a"
        bin_s = d / f"w3_{mode}"
        ls1 = run_cmd(cas_s, "build", "--release", "--jobs", extra["jobs"], "--emit-staticlib", str(lib_s), str(ws3 / "sliced_app"), **extra["env"])
        skeys1 = sig_keys(cas_s)
        lse = run_cmd(cas_s, "build", "--release", "--jobs", extra["jobs"], "-o", str(bin_s), str(ws3 / "sliced_app"), **extra["env"])
        assert all(v[0] == "HIT" for v in pkg_rows(lse).values()), (mode, lse)
        assert sig_keys(cas_s) == skeys1, mode
        ls2 = run_cmd(cas_s, "build", "--release", "--jobs", extra["jobs"], "--emit-staticlib", str(lib_s_sc), str(ws3 / "sliced_app"), PION_RT_SIMD_LIB="0", **extra["env"])
        skeys2 = sig_keys(cas_s) - skeys1
        rs1, rs2 = pkg_rows(ls1), pkg_rows(ls2)
        assert rs2["pure_side"] == ("HIT", rs1["pure_side"][1]), (mode, rs1, rs2)
        assert rs2["sliced_app"] == ("HIT", rs1["sliced_app"][1]), (mode, rs1, rs2)
        assert rs2["sliced_simd"][0] == "MISS" and len(skeys1) == 3 and len(skeys2) == 1, (mode, rs1, rs2, skeys1, skeys2)
        k0_sl_pre = rs1["sliced_simd"][1]
        assert_no_k0_artifacts(cas_s, k0_sl_pre)
        sk_ext = (skeys1 - {k for k in skeys1 if k.startswith(rs2["pure_side"][1]) or k.startswith(rs2["sliced_app"][1])}).pop()
        sk_scalar = next(iter(skeys2))

        scalar_chunks = pkg_obj_files(cas_s, sk_scalar)
        ext_chunks = pkg_obj_files(cas_s, sk_ext)
        assert len(scalar_chunks) >= 4 and len(ext_chunks) >= 4, (mode, len(scalar_chunks), len(ext_chunks))
        assert not objs_undef_pion_simd(scalar_chunks), (mode, "scalar slice leaked pion_simd_*")
        assert "pion_simd_find_byte_str" in objs_undef_pion_simd(ext_chunks), (mode, "ext slice missing pion_simd_find_byte_str")
        u_s, d_s = nm_undef_pion_simd(lib_s)
        assert not (u_s - d_s) and "pion_simd_find_byte_str" in d_s, (mode, "sliced archive wrong symbols", u_s, d_s)
        assert not nm_undef_pion_simd(lib_s_sc)[0], (mode, "sliced PION_RT_SIMD_LIB=0 archive leaked pion_simd_*")
        assert subprocess.check_output([str(bin_s)], text=True).strip() == "sv=1277"
        assert len(sig_keys(cas_s)) == 4, mode
        print(f"OK Case 4 mode={mode}: chunks={len(ext_chunks)}")

    # ------------------------------------------------------------------
    # Remote CAS: K0 queried before K_mode, SIMD pkg never uploaded to K0
    # ------------------------------------------------------------------
    print("=== Case 5: remote CAS K0-then-K_mode order & no K0 upload ===")
    state = CasServerState()
    srv, url = start_cas_server(state)
    try:
        cas_r_put_s = d / "cas_r_put_s"
        lib_r = d / "wr.a"
        lr1 = run_cmd(
            cas_r_put_s, "build", "--release", "--emit-staticlib", str(lib_r), str(ws1 / "simd_app"),
            PION_REMOTE_CAS_URL=url, PION_RT_SIMD_LIB="0",
        )
        rr1 = pkg_rows(lr1)
        k_pure_pre = rr1["pure_lib"][1]
        k_app_pre = rr1["simd_app"][1]
        k0_simd_pre = rr1["simd_direct"][1]
        put_keys_s = [key_from_path(p) for p, code in state.puts if code == 200]
        assert len(put_keys_s) == 3, (put_keys_s, rr1)
        k_pure = next(k for k in put_keys_s if k.startswith(k_pure_pre))
        k_app = next(k for k in put_keys_s if k.startswith(k_app_pre))
        k_simd_scalar = next(k for k in put_keys_s if k not in (k_pure, k_app))
        assert not k_simd_scalar.startswith(k0_simd_pre), (k_simd_scalar, k0_simd_pre)

        state.reset()
        cas_r_ext = d / "cas_r_ext"
        bin_r = d / "wr"
        lr2 = run_cmd(
            cas_r_ext, "build", "--release", "-o", str(bin_r), str(ws1 / "simd_app"),
            PION_REMOTE_CAS_URL=url,
        )
        rr2 = pkg_rows(lr2)
        assert rr2["pure_lib"] == ("HIT", k_pure_pre), rr2
        assert rr2["simd_app"] == ("HIT", k_app_pre), rr2
        assert rr2["simd_direct"][0] == "MISS", (rr1, rr2)

        get_seq_ext = [(key_from_path(p), code) for p, code in state.gets]
        put_keys_ext = [key_from_path(p) for p, code in state.puts if code == 200]
        assert len(put_keys_ext) == 1, f"expected only K_ext upload, got {put_keys_ext}"
        k_simd_ext = put_keys_ext[0]
        assert k_simd_ext != k_simd_scalar and not k_simd_ext.startswith(k0_simd_pre), (k_simd_ext, k_simd_scalar, k0_simd_pre)
        assert (k_pure, 200) in get_seq_ext and (k_app, 200) in get_seq_ext, get_seq_ext
        k0_matches = [k for k, c in get_seq_ext if c == 404 and k.startswith(k0_simd_pre)]
        assert k0_matches, f"expected K0 probe (404) for simd_direct: {get_seq_ext}"
        k0_simd = k0_matches[0]
        assert get_seq_ext.index((k0_simd, 404)) < get_seq_ext.index((k_simd_ext, 404)), get_seq_ext
        assert k0_simd not in put_keys_s and k0_simd not in put_keys_ext, (k0_simd, put_keys_s, put_keys_ext)

        state.reset()
        cas_r_ro_s = d / "cas_r_ro_s"
        lr3 = run_cmd(
            cas_r_ro_s, "build", "--release", "--emit-staticlib", str(lib_r), str(ws1 / "simd_app"),
            PION_REMOTE_CAS_URL=url, PION_REMOTE_CAS_READONLY="1", PION_RT_SIMD_LIB="0",
        )
        rr3 = pkg_rows(lr3)
        assert all(v[0] == "HIT" for v in rr3.values()), rr3
        gs3 = [(key_from_path(p), code) for p, code in state.gets]
        assert gs3.index((k0_simd, 404)) < gs3.index((k_simd_scalar, 200)), gs3
        assert not state.puts, state.puts

        state.reset()
        cas_r_ro_e = d / "cas_r_ro_e"
        lr4 = run_cmd(
            cas_r_ro_e, "build", "--release", "-o", str(bin_r), str(ws1 / "simd_app"),
            PION_REMOTE_CAS_URL=url, PION_REMOTE_CAS_READONLY="1",
        )
        rr4 = pkg_rows(lr4)
        assert all(v[0] == "HIT" for v in rr4.values()), rr4
        gs4 = [(key_from_path(p), code) for p, code in state.gets]
        assert gs4.index((k0_simd, 404)) < gs4.index((k_simd_ext, 200)), gs4
        assert not state.puts, state.puts
        state.reset()
        cas_r_ro_sl = d / "cas_r_ro_sl"
        lr5 = run_cmd(
            cas_r_ro_sl, "build", "--release", "--emit-staticlib", str(lib_r), str(ws1 / "simd_app"),
            PION_REMOTE_CAS_URL=url, PION_REMOTE_CAS_READONLY="1",
        )
        assert all(v[0] == "HIT" for v in pkg_rows(lr5).values()), lr5
        assert not state.puts, state.puts
        print("OK Case 5 (remote CAS K0->K_mode order, zero K0 uploads)")
    finally:
        srv.shutdown()

print("[PASS] extsimd_pkg_cas")
PY
