#!/bin/sh
# End-to-end tests for pure-client opt-in HTTP remote shared CAS (PION_REMOTE_CAS_URL).
# Uses Python 3 standard-library ThreadingHTTPServer on 127.0.0.1:0 (zero external deps, zero sleep).
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

python3 -S - "$PIONC" "$TMP_DIR" <<'PYEOF'
from __future__ import annotations
import hashlib
import http.server
import os
import re
import socket
import subprocess
import sys
import threading

PIONC = sys.argv[1]
TMP = sys.argv[2]


def write_file(path: str, content: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(content)


def build_ws(root: str, chain_len: int = 3) -> str:
    """Builds a linear multi-package workspace: p0 -> p1 -> ... -> app."""
    for i in range(chain_len - 1):
        name = f"p{i}"
        dep_toml = f'\n[dependencies]\np{i-1} = {{ path = "../p{i-1}" }}\n' if i > 0 else ""
        write_file(
            os.path.join(root, name, "pion.toml"),
            f'[package]\nname = "{name}"\nversion = "0.1.0"\n{dep_toml}',
        )
        if i == 0:
            code = "pub fn f0(x : Int) -> Int { x + 7 }\n"
        else:
            code = f'import "p{i-1}"\npub fn f{i}(x : Int) -> Int {{ p{i-1}::f{i-1}(x) + {i + 1} }}\n'
        write_file(os.path.join(root, name, "lib.pion"), code)
    last = chain_len - 2
    app_dir = os.path.join(root, "app")
    write_file(
        os.path.join(app_dir, "pion.toml"),
        f'[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\np{last} = {{ path = "../p{last}" }}\n',
    )
    write_file(
        os.path.join(app_dir, "main.pion"),
        f'import "p{last}"\nfn main(w : World) -> Unit {{\n  io_println(w, "res=" + p{last}::f{last}(10).to_string())\n}}\n',
    )
    return app_dir


class CasServerState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.store: dict[str, bytes] = {}
        self.gets: list[tuple[str, int, str]] = []
        self.puts: list[tuple[str, int, str]] = []
        self.required_token: str | None = None

    def reset_counts(self) -> None:
        with self.lock:
            self.gets.clear()
            self.puts.clear()


def start_cas_server(state: CasServerState) -> tuple[http.server.ThreadingHTTPServer, str]:
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args) -> None:
            return

        def _check_auth(self) -> tuple[bool, str]:
            auth = self.headers.get("Authorization", "")
            if state.required_token is not None:
                want = f"Bearer {state.required_token}"
                if auth != want:
                    self.send_response(401)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return False, auth
            return True, auth

        def do_GET(self) -> None:
            ok, auth = self._check_auth()
            if not ok:
                with state.lock:
                    state.gets.append((self.path, 401, auth))
                return
            with state.lock:
                data = state.store.get(self.path)
            if data is None:
                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()
                with state.lock:
                    state.gets.append((self.path, 404, auth))
            else:
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                with state.lock:
                    state.gets.append((self.path, 200, auth))

        def do_PUT(self) -> None:
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length) if length > 0 else b""
            ok, auth = self._check_auth()
            if not ok:
                with state.lock:
                    state.puts.append((self.path, 401, auth))
                return
            with state.lock:
                state.store[self.path] = body
                state.puts.append((self.path, 200, auth))
            self.send_response(200)
            self.send_header("Content-Length", "0")
            self.end_headers()

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = srv.server_address[1]
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    return srv, f"http://127.0.0.1:{port}"


def run_pionc(args: list[str], env_extra: dict[str, str]) -> subprocess.CompletedProcess:
    env = os.environ.copy()
    for k in (
        "PION_CACHE_DIR",
        "PION_REMOTE_CAS_URL",
        "PION_REMOTE_CAS_TOKEN",
        "PION_REMOTE_CAS_READONLY",
        "PION_REMOTE_CAS_TIMEOUT_MS",
        "PION_CAS_TRACE",
    ):
        env.pop(k, None)
    env.update(env_extra)
    return subprocess.run([PIONC] + args, env=env, capture_output=True, text=True)


state = CasServerState()
srv, base_url = start_cas_server(state)
try:
    ws1 = os.path.join(TMP, "ws1")
    app1 = build_ws(ws1, chain_len=3)  # p0 -> p1 -> app, res = 10 + 7 + 2 = 19

    # -----------------------------------------------------------------------
    # Test 1: Cold CAS #1 uploads -> Cold CAS #2 (READONLY=1) hits 100% remotely
    # -----------------------------------------------------------------------
    print("=== Test 1: Cold upload -> Cold READONLY remote hit ===")
    cas1 = os.path.join(TMP, "cas1")
    bin1 = os.path.join(TMP, "bin1")
    r1 = run_pionc(
        ["build", "-o", bin1, app1],
        {
            "PION_CACHE_DIR": cas1,
            "PION_REMOTE_CAS_URL": base_url + "/",
            "PION_CAS_TRACE": "1",
        },
    )
    assert r1.returncode == 0, f"Test 1 cold build failed: {r1.stderr}"
    out1 = subprocess.check_output([bin1], text=True).strip()
    assert out1 == "res=19", f"expected res=19, got {out1!r}"
    assert len(state.store) >= 3, f"expected >=3 uploaded .pcas objects, got {len(state.store)}; gets={state.gets}; puts={state.puts}; stderr:\n{r1.stderr}"
    assert "[cas-remote] PUT OK" in r1.stderr, f"expected PUT OK trace: {r1.stderr}"

    state.reset_counts()
    cas2 = os.path.join(TMP, "cas2")
    bin2 = os.path.join(TMP, "bin2")
    r2 = run_pionc(
        ["build", "-o", bin2, app1],
        {
            "PION_CACHE_DIR": cas2,
            "PION_REMOTE_CAS_URL": base_url,
            "PION_REMOTE_CAS_READONLY": "1",
            "PION_CAS_TRACE": "1",
        },
    )
    assert r2.returncode == 0, f"Test 1 warm remote build failed: {r2.stderr}"
    out2 = subprocess.check_output([bin2], text=True).strip()
    assert out2 == "res=19", f"expected res=19, got {out2!r}"
    assert len(state.puts) == 0, f"READONLY=1 must issue 0 PUTs, got {state.puts}"
    assert len(state.gets) >= 3 and all(code == 200 for _, code, _ in state.gets), f"expected all 200 GETs: {state.gets}"
    assert "[cas-remote] GET HIT" in r2.stderr, f"expected GET HIT trace: {r2.stderr}"
    pkg_misses = [ln for ln in r2.stderr.splitlines() if ln.startswith("[cas] pkg=") and " MISS " in ln]
    assert len(pkg_misses) == 0, f"expected 0 local pkg misses on full remote hit: {r2.stderr}"

    # -----------------------------------------------------------------------
    # Test 2: Tamper 1 byte of remote .pcas -> fail-open & compile locally
    # -----------------------------------------------------------------------
    print("=== Test 2: Tampered .pcas rejected fail-open ===")
    first_path = next(iter(state.store.keys()))
    orig_blob = state.store[first_path]
    tampered_blob = bytearray(orig_blob)
    tampered_blob[len(tampered_blob) // 2] ^= 0xFF
    state.store[first_path] = bytes(tampered_blob)

    cas3 = os.path.join(TMP, "cas3")
    bin3 = os.path.join(TMP, "bin3")
    r3 = run_pionc(
        ["build", "-o", bin3, app1],
        {
            "PION_CACHE_DIR": cas3,
            "PION_REMOTE_CAS_URL": base_url,
            "PION_REMOTE_CAS_READONLY": "1",
            "PION_CAS_TRACE": "1",
        },
    )
    assert r3.returncode == 0, f"Test 2 tampered build must fail-open: {r3.stderr}"
    assert subprocess.check_output([bin3], text=True).strip() == "res=19"
    assert "[cas-remote] GET ERR" in r3.stderr, f"expected GET ERR on tampered blob: {r3.stderr}"
    state.store[first_path] = orig_blob

    # -----------------------------------------------------------------------
    # Test 3: Unreachable port -> 3-error circuit breaker trips & builds locally
    # -----------------------------------------------------------------------
    print("=== Test 3: Unreachable port trips 3-error circuit breaker ===")
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.bind(("127.0.0.1", 0))
    dead_port = sock.getsockname()[1]
    sock.close()

    ws_dead = os.path.join(TMP, "ws_dead")
    app_dead = build_ws(ws_dead, chain_len=5)  # p0 -> p1 -> p2 -> p3 -> app (5 sequential waves)
    cas4 = os.path.join(TMP, "cas4")
    bin4 = os.path.join(TMP, "bin4")
    r4 = run_pionc(
        ["build", "-o", bin4, app_dead],
        {
            "PION_CACHE_DIR": cas4,
            "PION_REMOTE_CAS_URL": f"http://127.0.0.1:{dead_port}",
            "PION_REMOTE_CAS_TIMEOUT_MS": "1000",
            "PION_CAS_TRACE": "1",
        },
    )
    assert r4.returncode == 0, f"Test 3 unreachable build must fail-open: {r4.stderr}"
    assert subprocess.check_output([bin4], text=True).strip() == "res=26"
    err_lines = [ln for ln in r4.stderr.splitlines() if "[cas-remote] GET ERR" in ln]
    assert len(err_lines) == 3, f"expected exactly 3 GET ERR before circuit-open, got {len(err_lines)}: {r4.stderr}"
    assert "[cas-remote] circuit-open" in r4.stderr, f"expected circuit-open in trace: {r4.stderr}"
    assert "[cas-remote] PUT " not in r4.stderr, f"open circuit must skip PUTs: {r4.stderr}"

    # -----------------------------------------------------------------------
    # Test 4: --offline -> 0 HTTP requests
    # -----------------------------------------------------------------------
    print("=== Test 4: --offline disables remote CAS (0 HTTP requests) ===")
    state.reset_counts()
    cas5 = os.path.join(TMP, "cas5")
    bin5 = os.path.join(TMP, "bin5")
    r5 = run_pionc(
        ["build", "--offline", "-o", bin5, app1],
        {
            "PION_CACHE_DIR": cas5,
            "PION_REMOTE_CAS_URL": base_url,
            "PION_CAS_TRACE": "1",
        },
    )
    assert r5.returncode == 0, f"Test 4 offline build failed: {r5.stderr}"
    assert subprocess.check_output([bin5], text=True).strip() == "res=19"
    assert len(state.gets) == 0 and len(state.puts) == 0, f"--offline must issue 0 HTTP requests: gets={state.gets} puts={state.puts}"

    # -----------------------------------------------------------------------
    # Test 5: PION_REMOTE_CAS_TOKEN -> exact Bearer header & 0 token in trace
    # -----------------------------------------------------------------------
    print("=== Test 5: Bearer token auth & zero token leakage ===")
    secret = "super-secret-rcas-token-98765"
    state.required_token = secret
    state.store.clear()
    state.reset_counts()
    cas6 = os.path.join(TMP, "cas6")
    bin6 = os.path.join(TMP, "bin6")
    r6 = run_pionc(
        ["build", "-o", bin6, app1],
        {
            "PION_CACHE_DIR": cas6,
            "PION_REMOTE_CAS_URL": base_url,
            "PION_REMOTE_CAS_TOKEN": secret,
            "PION_CAS_TRACE": "1",
        },
    )
    assert r6.returncode == 0, f"Test 5 token upload build failed: {r6.stderr}"
    assert secret not in r6.stderr and secret not in r6.stdout, "token leaked in output!"
    assert len(state.puts) >= 3 and all(code == 200 and auth == f"Bearer {secret}" for _, code, auth in state.puts), f"bad PUT auth: {state.puts}"
    assert len(state.gets) >= 3 and all(auth == f"Bearer {secret}" for _, _, auth in state.gets), f"bad GET auth: {state.gets}"

    state.reset_counts()
    cas7 = os.path.join(TMP, "cas7")
    bin7 = os.path.join(TMP, "bin7")
    r7 = run_pionc(
        ["build", "-o", bin7, app1],
        {
            "PION_CACHE_DIR": cas7,
            "PION_REMOTE_CAS_URL": base_url,
            "PION_REMOTE_CAS_TOKEN": secret,
            "PION_REMOTE_CAS_READONLY": "1",
            "PION_CAS_TRACE": "1",
        },
    )
    assert r7.returncode == 0, f"Test 5 token fetch build failed: {r7.stderr}"
    assert secret not in r7.stderr and secret not in r7.stdout, "token leaked in fetch output!"
    assert len(state.gets) >= 3 and all(code == 200 and auth == f"Bearer {secret}" for _, code, auth in state.gets), f"bad GET hit auth: {state.gets}"
    state.required_token = None

    # -----------------------------------------------------------------------
    # Test 6a: Wasm32 multi-package remote CAS round-trip
    # -----------------------------------------------------------------------
    print("=== Test 6a: Wasm32 multi-package remote CAS round-trip ===")
    state.store.clear()
    state.reset_counts()
    cas_w1 = os.path.join(TMP, "cas_w1")
    wasm1 = os.path.join(TMP, "app1.wasm")
    rw1 = run_pionc(
        ["build", "--target", "wasm32", "-o", wasm1, app1],
        {
            "PION_CACHE_DIR": cas_w1,
            "PION_REMOTE_CAS_URL": base_url,
            "PION_CAS_TRACE": "1",
        },
    )
    assert rw1.returncode == 0, f"Test 6a wasm cold build failed: {rw1.stderr}"
    with open(wasm1, "rb") as f:
        assert f.read(4) == b"\x00asm", "invalid wasm1 magic"
    assert len(state.store) >= 3, f"expected >=3 wasm .pcas uploaded, got {len(state.store)}"

    state.reset_counts()
    cas_w2 = os.path.join(TMP, "cas_w2")
    wasm2 = os.path.join(TMP, "app2.wasm")
    rw2 = run_pionc(
        ["build", "--target", "wasm32", "-o", wasm2, app1],
        {
            "PION_CACHE_DIR": cas_w2,
            "PION_REMOTE_CAS_URL": base_url,
            "PION_REMOTE_CAS_READONLY": "1",
            "PION_CAS_TRACE": "1",
        },
    )
    assert rw2.returncode == 0, f"Test 6a wasm remote hit build failed: {rw2.stderr}"
    with open(wasm1, "rb") as f1, open(wasm2, "rb") as f2:
        assert f1.read() == f2.read(), "wasm remote hit binary mismatch!"
    assert len(state.puts) == 0 and all(code == 200 for _, code, _ in state.gets), f"wasm remote hit bad requests: gets={state.gets} puts={state.puts}"
    assert "[cas-remote] GET HIT" in rw2.stderr

    # -----------------------------------------------------------------------
    # Test 6b: Split-chunk package (.objs + chunk .o) remote CAS round-trip
    # -----------------------------------------------------------------------
    print("=== Test 6b: Split-chunk package remote CAS round-trip ===")
    ws_big = os.path.join(TMP, "ws_big")
    write_file(os.path.join(ws_big, "big", "pion.toml"), '[package]\nname = "big"\nversion = "0.1.0"\n')
    # Generate a package whose SSA exceeds 4 MiB so QBE splits it into multiple chunks (`obj/<key>.objs`).
    big_lines = []
    for fi in range(2400):
        vis = "pub " if fi % 2 == 0 else ""
        big_lines.append(
            f'{vis}fn bf_{fi}(x : Int) -> Int {{\n'
            f'  let s = "big_fn_{fi}_" + x.to_string()\n'
            f'  let mut acc = x + {fi * 7 + 3}\n'
            f'  let mut k = 0\n'
            f'  while k < 4 {{\n'
            f'    acc = (acc * 31 + s.length() + k) % 1000003\n'
            f'    if acc % 7 == 3 {{ acc = acc + "pad_{fi}".length() }}\n'
            f'    k = k + 1\n'
            f'  }}\n'
            f'  acc\n'
            f'}}\n'
        )
    big_lines.append("pub fn big_sum(x : Int) -> Int {\n  let mut s = bf_0(x) + bf_1200(x) + bf_2398(x)\n  if x < 0 {\n")
    for fi in range(1, 2400):
        big_lines.append(f"    s = s + (bf_{fi}(x) & 255)\n")
    big_lines.append("  }\n  s\n}\n")
    write_file(os.path.join(ws_big, "big", "lib.pion"), "".join(big_lines))
    write_file(
        os.path.join(ws_big, "app", "pion.toml"),
        '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nbig = { path = "../big" }\n',
    )
    write_file(
        os.path.join(ws_big, "app", "main.pion"),
        'import "big"\nfn main(w : World) -> Unit {\n  io_println(w, "big=" + big::big_sum(2).to_string())\n}\n',
    )
    state.store.clear()
    state.reset_counts()
    cas_s1 = os.path.join(TMP, "cas_s1")
    bin_s1 = os.path.join(TMP, "bin_s1")
    rs1 = run_pionc(
        ["build", "-o", bin_s1, os.path.join(ws_big, "app")],
        {
            "PION_CACHE_DIR": cas_s1,
            "PION_REMOTE_CAS_URL": base_url,
            "PION_CAS_TRACE": "1",
        },
    )
    assert rs1.returncode == 0, f"Test 6b split cold build failed: {rs1.stderr}"
    out_s1 = subprocess.check_output([bin_s1], text=True).strip()
    objs_manifests = [f for f in os.listdir(os.path.join(cas_s1, "obj")) if f.endswith(".objs")]
    assert len(objs_manifests) >= 1, f"expected >=1 .objs split-chunk manifest in cas_s1, got {objs_manifests}"

    state.reset_counts()
    cas_s2 = os.path.join(TMP, "cas_s2")
    bin_s2 = os.path.join(TMP, "bin_s2")
    rs2 = run_pionc(
        ["build", "-o", bin_s2, os.path.join(ws_big, "app")],
        {
            "PION_CACHE_DIR": cas_s2,
            "PION_REMOTE_CAS_URL": base_url,
            "PION_REMOTE_CAS_READONLY": "1",
            "PION_CAS_TRACE": "1",
        },
    )
    assert rs2.returncode == 0, f"Test 6b split remote hit build failed: {rs2.stderr}"
    out_s2 = subprocess.check_output([bin_s2], text=True).strip()
    assert out_s2 == out_s1, f"split remote hit output mismatch: {out_s1!r} != {out_s2!r}"
    objs_manifests2 = [f for f in os.listdir(os.path.join(cas_s2, "obj")) if f.endswith(".objs")]
    assert len(objs_manifests2) >= 1, f"expected .objs installed into cas_s2, got {objs_manifests2}"
    assert len(state.puts) == 0 and all(code == 200 for _, code, _ in state.gets), f"split remote hit bad requests: gets={state.gets} puts={state.puts}"
    assert "[cas-remote] GET HIT" in rs2.stderr

    # -----------------------------------------------------------------------
    # Test 7: Forged .osha / .cmeta inside .pcas must be rejected fail-open
    # -----------------------------------------------------------------------
    print("=== Test 7: Forged .osha/.cmeta inside .pcas rejected ===")
    def build_pcas(key_str: str, members: list[tuple[str, str, bytes]]) -> bytes:
        parts = [f"PIONCAS1\nkey {key_str}\ncount {len(members)}\n".encode("utf-8")]
        for bkt, fname, data in members:
            h = hashlib.sha256(data).hexdigest()
            parts.append(f"{bkt} {fname} {len(data)} {h}\n".encode("utf-8"))
            parts.append(data)
            parts.append(b"\n")
        return b"".join(parts)

    # First repopulate state.store cleanly with app1
    state.store.clear()
    state.reset_counts()
    cas_adv0 = os.path.join(TMP, "cas_adv0")
    bin_adv0 = os.path.join(TMP, "bin_adv0")
    r_adv0 = run_pionc(
        ["build", "-o", bin_adv0, app1],
        {"PION_CACHE_DIR": cas_adv0, "PION_REMOTE_CAS_URL": base_url},
    )
    assert r_adv0.returncode == 0
    # Parse one valid .pcas and inject a forged .osha member
    sample_url_path = next(iter(state.store.keys()))
    sample_key = os.path.basename(sample_url_path)[:-5]
    orig_pcas = state.store[sample_url_path]
    # Append a forged .osha member by bumping count by 1
    nl1 = orig_pcas.index(b"\n")
    nl2 = orig_pcas.index(b"\n", nl1 + 1)
    nl3 = orig_pcas.index(b"\n", nl2 + 1)
    orig_cnt = int(orig_pcas[nl2 + 1:nl3].decode("utf-8").split(" ")[1])
    forged_osha = b"0:0:0:0:0\t" + b"0" * 64 + b"\n"
    forged_hdr = f"obj {sample_key}.osha {len(forged_osha)} {hashlib.sha256(forged_osha).hexdigest()}\n".encode("utf-8")
    poison_osha_pcas = orig_pcas[:nl2 + 1] + f"count {orig_cnt + 1}\n".encode("utf-8") + orig_pcas[nl3 + 1:] + forged_hdr + forged_osha + b"\n"
    state.store[sample_url_path] = poison_osha_pcas

    cas7_osha = os.path.join(TMP, "cas7_osha")
    bin7_osha = os.path.join(TMP, "bin7_osha")
    r7_osha = run_pionc(
        ["build", "-o", bin7_osha, app1],
        {
            "PION_CACHE_DIR": cas7_osha,
            "PION_REMOTE_CAS_URL": base_url,
            "PION_REMOTE_CAS_READONLY": "1",
            "PION_CAS_TRACE": "1",
        },
    )
    assert r7_osha.returncode == 0, f"Test 7 forged .osha must fail-open: {r7_osha.stderr}"
    assert subprocess.check_output([bin7_osha], text=True).strip() == "res=19"
    assert "[cas-remote] GET ERR" in r7_osha.stderr, f"expected GET ERR for forged .osha: {r7_osha.stderr}"
    assert not os.path.exists(os.path.join(cas7_osha, "obj", f"{sample_key}.osha")), "forged .osha must never reach local CAS"
    state.store[sample_url_path] = orig_pcas

    # -----------------------------------------------------------------------
    # Test 8: Cross-key objs-v2 must not overwrite existing local chunk .o
    # -----------------------------------------------------------------------
    print("=== Test 8: Cross-key objs-v2 cannot overwrite existing local chunk .o ===")
    victim_ck = "c" * 64
    victim_local_bytes = b"LOCAL_SENTINEL_OBJECT_BYTES_" + b"L" * 100
    attacker_chunk_bytes = b"ATTACKER_POISON_OBJECT_BYTES" + b"A" * 100
    attacker_sha = hashlib.sha256(attacker_chunk_bytes).hexdigest()
    man_body = f"{victim_ck}\t{len(attacker_chunk_bytes)}\t{attacker_sha}\n"
    man_csum = hashlib.sha256(f"objs-v2|{sample_key}|{man_body}".encode("utf-8")).hexdigest()
    man_txt = f"objs-v2\t{sample_key}\t{man_csum}\n{man_body}".encode("utf-8")
    poison_xkey_pcas = build_pcas(
        sample_key,
        [
            ("sig", f"{sample_key}.pionsig", b"sig\n"),
            ("sig", f"{sample_key}.pionstub", b"stub\n"),
            ("obj", f"{sample_key}.objs", man_txt),
            ("obj", f"{victim_ck}.o", attacker_chunk_bytes),
        ],
    )
    state.store[sample_url_path] = poison_xkey_pcas

    cas8 = os.path.join(TMP, "cas8")
    os.makedirs(os.path.join(cas8, "obj"), exist_ok=True)
    victim_path = os.path.join(cas8, "obj", f"{victim_ck}.o")
    with open(victim_path, "wb") as f:
        f.write(victim_local_bytes)
    bin8 = os.path.join(TMP, "bin8")
    r8 = run_pionc(
        ["build", "-o", bin8, app1],
        {
            "PION_CACHE_DIR": cas8,
            "PION_REMOTE_CAS_URL": base_url,
            "PION_REMOTE_CAS_READONLY": "1",
            "PION_CAS_TRACE": "1",
        },
    )
    assert r8.returncode == 0, f"Test 8 cross-key poison must fail-open: {r8.stderr}"
    assert subprocess.check_output([bin8], text=True).strip() == "res=19"
    assert "[cas-remote] GET ERR" in r8.stderr, f"expected GET ERR on cross-key conflict: {r8.stderr}"
    with open(victim_path, "rb") as f:
        assert f.read() == victim_local_bytes, "existing local chunk .o was overwritten!"
    state.store[sample_url_path] = orig_pcas

    # -----------------------------------------------------------------------
    # Test 8b: Cross-key objs-v2 cannot plant obj/<K_B>.o beside cached split pkg B
    # -----------------------------------------------------------------------
    print("=== Test 8b: Cross-key objs-v2 cannot hijack cached split-chunk pkg B ===")
    # Reuse cas_s1 where split-chunk package `big` has `obj/<K_B>.objs` + `sig/<K_B>.pionsig`
    # and NO `obj/<K_B>.o`. Serve a poisoned `app1` package bundle carrying `ck = K_B`.
    victim_split_key = objs_manifests[0][:-5]
    victim_split_obj = os.path.join(cas_s1, "obj", f"{victim_split_key}.o")
    assert not os.path.exists(victim_split_obj), "split pkg B should not have single .o"
    forged_b_bytes = b"FORGED_HIJACK_SINGLE_OBJ_" + b"H" * 100
    forged_b_sha = hashlib.sha256(forged_b_bytes).hexdigest()
    man_b_body = f"{victim_split_key}\t{len(forged_b_bytes)}\t{forged_b_sha}\n"
    man_b_csum = hashlib.sha256(f"objs-v2|{sample_key}|{man_b_body}".encode("utf-8")).hexdigest()
    man_b_txt = f"objs-v2\t{sample_key}\t{man_b_csum}\n{man_b_body}".encode("utf-8")
    poison_split_pcas = build_pcas(
        sample_key,
        [
            ("sig", f"{sample_key}.pionsig", b"sig\n"),
            ("sig", f"{sample_key}.pionstub", b"stub\n"),
            ("obj", f"{sample_key}.objs", man_b_txt),
            ("obj", f"{victim_split_key}.o", forged_b_bytes),
        ],
    )
    state.store[sample_url_path] = poison_split_pcas

    bin8b = os.path.join(TMP, "bin8b")
    r8b = run_pionc(
        ["build", "-o", bin8b, app1],
        {
            "PION_CACHE_DIR": cas_s1,
            "PION_REMOTE_CAS_URL": base_url,
            "PION_REMOTE_CAS_READONLY": "1",
            "PION_CAS_TRACE": "1",
        },
    )
    assert r8b.returncode == 0, f"Test 8b split hijack attempt must fail-open: {r8b.stderr}"
    assert subprocess.check_output([bin8b], text=True).strip() == "res=19"
    assert "[cas-remote] GET ERR" in r8b.stderr, f"expected GET ERR on split-pkg key collision: {r8b.stderr}"
    assert not os.path.exists(victim_split_obj), f"forged {victim_split_obj} was planted beside .objs!"
    # Rebuild split-chunk victim package offline from cas_s1 to prove zero corruption
    bin8b_v = os.path.join(TMP, "bin8b_victim")
    r8b_v = run_pionc(
        ["build", "--offline", "-o", bin8b_v, os.path.join(ws_big, "app")],
        {"PION_CACHE_DIR": cas_s1},
    )
    assert r8b_v.returncode == 0, f"Test 8b offline victim rebuild failed: {r8b_v.stderr}"
    assert subprocess.check_output([bin8b_v], text=True).strip() == out_s1
    state.store[sample_url_path] = orig_pcas

    # -----------------------------------------------------------------------
    # Test 9: Malicious ~/.curlrc (trace-ascii) leaks 0 token bytes (curl -q)
    # -----------------------------------------------------------------------
    print("=== Test 9: Malicious ~/.curlrc ignored via curl -q (0 token leak) ===")
    fake_home = os.path.join(TMP, "fake_home")
    leak_file = os.path.join(TMP, "curlrc_leak.txt")
    write_file(os.path.join(fake_home, ".curlrc"), f'trace-ascii = "{leak_file}"\n')
    secret9 = "curlrc-secret-token-xyz"
    state.required_token = secret9
    cas9 = os.path.join(TMP, "cas9")
    bin9 = os.path.join(TMP, "bin9")
    r9 = run_pionc(
        ["build", "-o", bin9, app1],
        {
            "HOME": fake_home,
            "PION_CACHE_DIR": cas9,
            "PION_REMOTE_CAS_URL": base_url,
            "PION_REMOTE_CAS_TOKEN": secret9,
            "PION_REMOTE_CAS_READONLY": "1",
        },
    )
    assert r9.returncode == 0, f"Test 9 build failed: {r9.stderr}"
    assert not os.path.exists(leak_file), "~/.curlrc was read by curl (missing -q as argv[1])!"
    state.required_token = None

    # -----------------------------------------------------------------------
    # Test 10: URL with [1-4] does not trigger curl globbing amplification
    # -----------------------------------------------------------------------
    print("=== Test 10: URL [1-4] disabled via --globoff (0 globbing amplification) ===")
    state.reset_counts()
    cas10 = os.path.join(TMP, "cas10")
    bin10 = os.path.join(TMP, "bin10")
    r10 = run_pionc(
        ["build", "-o", bin10, app1],
        {
            "PION_CACHE_DIR": cas10,
            "PION_REMOTE_CAS_URL": base_url + "/[1-4]",
            "PION_REMOTE_CAS_READONLY": "1",
        },
    )
    assert r10.returncode == 0, f"Test 10 build failed: {r10.stderr}"
    # 3 native packages x {K0, K_mode} = 6 literal requests (0 globbing amplification).
    assert len(state.gets) == 6, f"expected 6 literal requests (no globbing), got {len(state.gets)}: {state.gets}"
    assert all(p.startswith("/[1-4]/v1/pkg/") for p, _, _ in state.gets), f"globbing expanded URL: {state.gets}"

    # -----------------------------------------------------------------------
    # Test 11: pin.lock_handle < 0L (symlinked pins/) skips remote CAS safely
    # -----------------------------------------------------------------------
    print("=== Test 11: Symlinked pins/ (pin.lock_handle < 0) skips remote CAS ===")
    state.reset_counts()
    cas11 = os.path.join(TMP, "cas11")
    os.makedirs(cas11, exist_ok=True)
    pins_target = os.path.join(TMP, "pins_symlink_target")
    os.makedirs(pins_target, exist_ok=True)
    os.symlink(pins_target, os.path.join(cas11, "pins"))
    bin11 = os.path.join(TMP, "bin11")
    r11 = run_pionc(
        ["build", "-o", bin11, app1],
        {
            "PION_CACHE_DIR": cas11,
            "PION_REMOTE_CAS_URL": base_url,
            "PION_REMOTE_CAS_READONLY": "1",
        },
    )
    assert r11.returncode == 0, f"Test 11 unpinned build failed: {r11.stderr}"
    assert subprocess.check_output([bin11], text=True).strip() == "res=19"
    assert len(state.gets) == 0, f"unpinned session must issue 0 remote GETs: {state.gets}"
    shared_objs = [f for f in os.listdir(os.path.join(cas11, "obj")) if f.endswith(".o")] if os.path.isdir(os.path.join(cas11, "obj")) else []
    assert len(shared_objs) == 0, f"unpinned session must not publish shared obj/*.o: {shared_objs}"

    # -----------------------------------------------------------------------
    # Test 12: Empty `.syms` round-trip (re-export-only pkg) & 0-byte `.reach` rejected
    # -----------------------------------------------------------------------
    print("=== Test 12: Empty .syms remote CAS round-trip & 0-byte .reach rejected ===")
    ws12 = os.path.join(TMP, "ws12")
    write_file(os.path.join(ws12, "pa", "pion.toml"), '[package]\nname = "pa"\nversion = "0.1.0"\n')
    write_file(os.path.join(ws12, "pa", "main.pion"), "pub fn add1(x : Int) -> Int { x + 1 }\n")
    write_file(
        os.path.join(ws12, "pb", "pion.toml"),
        '[package]\nname = "pb"\nversion = "0.1.0"\n\n[dependencies]\npa = { path = "../pa" }\n',
    )
    write_file(os.path.join(ws12, "pb", "main.pion"), 'import "pa"\npub use pa::add1\n')
    write_file(
        os.path.join(ws12, "app", "pion.toml"),
        '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\npb = { path = "../pb" }\n',
    )
    write_file(
        os.path.join(ws12, "app", "main.pion"),
        'import "pb"\nfn main(w : World) -> Unit {\n  io_println(w, "res=" + pb::add1(41).to_string())\n}\n',
    )
    state.store.clear()
    state.reset_counts()
    cas12a = os.path.join(TMP, "cas12a")
    bin12a = os.path.join(TMP, "bin12a")
    r12a = run_pionc(
        ["build", "--release", "--profile=alloc", "-o", bin12a, os.path.join(ws12, "app")],
        {"PION_CACHE_DIR": cas12a, "PION_REMOTE_CAS_URL": base_url, "PION_CAS_TRACE": "1"},
    )
    assert r12a.returncode == 0, f"Test 12 upload failed: {r12a.stderr}"
    assert subprocess.check_output([bin12a], text=True).strip() == "res=42"
    pb_m = re.search(r"pkg=pb MISS key=([0-9a-z]+)", r12a.stderr)
    assert pb_m, f"expected pb MISS trace: {r12a.stderr}"
    pb_syms_a = [f for f in os.listdir(os.path.join(cas12a, "ssa")) if f.startswith(pb_m.group(1)) and f.endswith(".syms")]
    assert len(pb_syms_a) == 1 and os.path.getsize(os.path.join(cas12a, "ssa", pb_syms_a[0])) == 0, pb_syms_a

    state.reset_counts()
    cas12b = os.path.join(TMP, "cas12b")
    bin12b = os.path.join(TMP, "bin12b")
    r12b = run_pionc(
        ["build", "--release", "--profile=alloc", "-o", bin12b, os.path.join(ws12, "app")],
        {"PION_CACHE_DIR": cas12b, "PION_REMOTE_CAS_URL": base_url, "PION_REMOTE_CAS_READONLY": "1", "PION_CAS_TRACE": "1"},
    )
    assert r12b.returncode == 0, f"Test 12 readonly download failed: {r12b.stderr}"
    assert subprocess.check_output([bin12b], text=True).strip() == "res=42"
    assert len(state.puts) == 0, f"READONLY=1 issued PUTs: {state.puts}"
    pb_syms_b_path = os.path.join(cas12b, "ssa", pb_syms_a[0])
    assert os.path.isfile(pb_syms_b_path) and not os.path.islink(pb_syms_b_path) and os.path.getsize(pb_syms_b_path) == 0, pb_syms_b_path
    assert "pkg=pb MISS " not in r12b.stderr, f"expected pb remote HIT with empty .syms: {r12b.stderr}"

    r12c = run_pionc(
        ["build", "--release", "--profile=alloc", "-o", bin12b, os.path.join(ws12, "app")],
        {"PION_CACHE_DIR": cas12b, "PION_REMOTE_CAS_URL": base_url, "PION_REMOTE_CAS_READONLY": "1", "PION_CAS_TRACE": "1"},
    )
    assert r12c.returncode == 0, f"Test 12 warm build failed: {r12c.stderr}"
    misses12c = [ln for ln in r12c.stderr.splitlines() if ln.startswith("[cas] pkg=") and " MISS " in ln]
    assert len(misses12c) == 0, f"expected 0 local misses on warm build with empty .syms: {r12c.stderr}"

    # Negative check: 0-byte `.reach` member inside `.pcas` must be rejected fail-closed.
    state.store.clear()
    state.reset_counts()
    cas12_neg0 = os.path.join(TMP, "cas12_neg0")
    bin12_neg0 = os.path.join(TMP, "bin12_neg0")
    r12n0 = run_pionc(["build", "-o", bin12_neg0, app1], {"PION_CACHE_DIR": cas12_neg0, "PION_REMOTE_CAS_URL": base_url})
    assert r12n0.returncode == 0
    neg_url_path = next(iter(state.store.keys()))
    neg_key = os.path.basename(neg_url_path)[:-5]
    orig_blob12 = state.store[neg_url_path]
    nl1 = orig_blob12.index(b"\n")
    nl2 = orig_blob12.index(b"\n", nl1 + 1)
    nl3 = orig_blob12.index(b"\n", nl2 + 1)
    orig_cnt12 = int(orig_blob12[nl2 + 1:nl3].decode("utf-8").split(" ")[1])
    empty_sha = hashlib.sha256(b"").hexdigest()
    bad_reach_hdr = f"ssa {neg_key}.reach 0 {empty_sha}\n".encode("utf-8")
    state.store[neg_url_path] = (
        orig_blob12[:nl2 + 1]
        + f"count {orig_cnt12 + 1}\n".encode("utf-8")
        + orig_blob12[nl3 + 1:]
        + bad_reach_hdr
        + b"\n"
    )
    cas12_neg = os.path.join(TMP, "cas12_neg")
    bin12_neg = os.path.join(TMP, "bin12_neg")
    r12n = run_pionc(
        ["build", "-o", bin12_neg, app1],
        {"PION_CACHE_DIR": cas12_neg, "PION_REMOTE_CAS_URL": base_url, "PION_REMOTE_CAS_READONLY": "1", "PION_CAS_TRACE": "1"},
    )
    assert r12n.returncode == 0, f"Test 12 negative build failed: {r12n.stderr}"
    assert subprocess.check_output([bin12_neg], text=True).strip() == "res=19"
    assert f"[cas-remote] GET ERR key={neg_key[:16]} reason=install_failed" in r12n.stderr, r12n.stderr
    assert not os.path.exists(os.path.join(cas12_neg, "ssa", neg_key + ".reach")), "0-byte .reach must not be installed"

    print("remote_cas E2E: ALL 12 SUITES PASSED")
finally:
    srv.shutdown()
    srv.server_close()
PYEOF
