import json
from pathlib import Path
import random
import subprocess
import sys
import tempfile

pionc = Path(sys.argv[1]).resolve()


def leb(x):
    out = bytearray()
    while x >= 128:
        out.append((x & 127) | 128)
        x >>= 7
    out.append(x)
    return bytes(out)


def vector(items):
    return leb(len(items)) + b"".join(items)


def text(x):
    raw = x.encode("utf-8")
    return leb(len(raw)) + raw


def section(code, payload):
    return bytes([code]) + leb(len(payload)) + payload


def fixture(edges, roots, names=None, start=None, refs=(), pads=None):
    count = len(edges)
    names = names or [f"fn{i}" for i in range(count)]
    pads = pads or [0] * count
    bodies = [b"\x00" + b"\x01" * pad + b"".join(b"\x10" + leb(v) for v in row) + b"\x0b"
              for pad, row in zip(pads, edges)]
    payloads = [leb(len(body)) + body for body in bodies]
    data = b"\x00asm\x01\x00\x00\x00" + section(1, b"\x01\x60\x00\x00")
    data += section(3, vector([b"\x00"] * count))
    if refs:
        data += section(4, b"\x01\x70\x00" + leb(len(refs)))
    data += section(7, vector([text(f"entry{i}") + b"\x00" + leb(i) for i in roots]))
    if start is not None:
        data += section(8, leb(start))
    if refs:
        data += section(9, b"\x01\x00\x41\x00\x0b" + vector([leb(i) for i in refs]))
    data += section(10, vector(payloads))
    data += section(0, text("name") + section(1, vector([leb(i) + text(name) for i, name in enumerate(names)])))
    return data, list(map(len, payloads))


def reachable(edges, roots, cut=-1):
    seen = set()
    rest = list(roots)
    while rest:
        u = rest.pop()
        if u != cut and u not in seen:
            seen.add(u)
            rest.extend(edges[u])
    return seen


def run(path, *flags, success=True):
    result = subprocess.run([pionc, "diag", "wasm-size", path, *flags, "--json"],
                            capture_output=True, text=True, encoding="utf-8", check=False)
    assert (result.returncode == 0) == success, result
    assert len(result.stdout.splitlines()) <= 50
    return json.loads(result.stdout)


with tempfile.TemporaryDirectory() as tmp:
    file = Path(tmp) / "graph.wasm"
    old = Path(tmp) / "old.wasm"
    edges = [[2, 3], [3], [4], [4], [3], [], []]
    roots = [0, 1]
    raw, weights = fixture(edges, roots, names=["α", "b", "c", "d", "e", "unreached", "f"], start=6)
    file.write_bytes(raw)
    old.write_bytes(fixture([[2], [2], [], []], [0], names=["α", "b", "c", "gone"])[0])
    report = run(file, "--what-if-cut", "α", "--diff", old)
    assert report["total_bytes"] == len(raw) == sum(report["sections"].values())
    assert report["what_if_cut"]["saved_code_bytes"] == weights[0] + weights[2]
    assert report["what_if_cut"]["dominated_count"] == 1
    assert report["diff"]["total_delta_bytes"] == len(raw) - old.stat().st_size
    assert sum(report["diff"]["sections"].values()) == report["diff"]["total_delta_bytes"]
    assert {"added", "removed", "resized"} == {x["status"] for x in report["diff"]["top_changes"]}
    assert run(file, "--what-if-cut", "unreached")["what_if_cut"]["saved_code_bytes"] == 0
    assert run(file, "--what-if-cut", "#6")["what_if_cut"]["saved_code_bytes"] == weights[6]
    assert not run(file, "--what-if-cut", "#99", success=False)["ok"]
    file.write_bytes(fixture([[1], [], []], [0], refs=[1, 2])[0])
    retained = {row["index"]: row for row in run(file)["top_retained"]}
    assert [node["index"] for node in retained[1]["chain"]] == [0, 1]
    assert retained[2]["entry_kind"] == "address_taken"

    rng = random.Random(103)
    for _ in range(25):
        n = rng.randint(2, 14)
        edges = [[rng.randrange(n) for _ in range(rng.randrange(5))] for _ in range(n)]
        roots = rng.sample(range(n), rng.randint(1, n))
        raw, weights = fixture(edges, roots)
        file.write_bytes(raw)
        got = {row["index"]: row for row in run(file)["top_retained"]}
        all_reachable = reachable(edges, roots)
        assert set(got) == all_reachable
        for u in got:
            removed = all_reachable - reachable(edges, roots, u)
            assert got[u]["dominated_count"] == len(removed) - 1
            assert got[u]["retained_bytes"] == sum(weights[i] for i in removed)

    file.write_bytes(raw[:-1])
    assert not run(file, success=False)["ok"]

    # Function named `#helper` must resolve by name, while `#0` resolves by index.
    hash_named, hash_weights = fixture([[]], [0], names=["#helper"])
    file.write_bytes(hash_named)
    assert run(file, "--what-if-cut", "#helper")["what_if_cut"]["saved_code_bytes"] == hash_weights[0]
    assert run(file, "--what-if-cut", "#0")["what_if_cut"]["saved_code_bytes"] == hash_weights[0]

    # Distinct imports `(a.b, c)` vs `(a, b.c)` must not collide in `--diff`.
    def import_fixture(mod, field):
        imp = section(2, vector([text(mod) + text(field) + b"\x00\x00"]))
        return b"\x00asm\x01\x00\x00\x00" + section(1, b"\x01\x60\x00\x00") + imp

    file.write_bytes(import_fixture("a.b", "c"))
    old.write_bytes(import_fixture("a", "b.c"))
    imp_diff = run(file, "--diff", old)["diff"]
    assert imp_diff["added"] == 1 and imp_diff["removed"] == 1, imp_diff

    # Dual exports of the same function in opposite orders must diff as 0 changes.
    def dual_export_fixture(first, second):
        body = b"\x00\x0b"
        return (
            b"\x00asm\x01\x00\x00\x00"
            + section(1, b"\x01\x60\x00\x00")
            + section(3, b"\x01\x00")
            + section(7, vector([text(first) + b"\x00\x00", text(second) + b"\x00\x00"]))
            + section(10, vector([leb(len(body)) + body]))
        )

    file.write_bytes(dual_export_fixture("a", "b"))
    old.write_bytes(dual_export_fixture("b", "a"))
    exp_diff = run(file, "--diff", old)["diff"]
    assert exp_diff["added"] == 0 and exp_diff["removed"] == 0 and exp_diff["top_changes"] == [], exp_diff
    # Both export aliases must resolve under `--what-if-cut` regardless of export order.
    assert run(file, "--what-if-cut", "a")["what_if_cut"]["saved_code_bytes"] == 3
    assert run(file, "--what-if-cut", "b")["what_if_cut"]["saved_code_bytes"] == 3
    assert run(old, "--what-if-cut", "a")["what_if_cut"]["saved_code_bytes"] == 3
    assert run(old, "--what-if-cut", "b")["what_if_cut"]["saved_code_bytes"] == 3

    # Strict Wasm 2.0 decoder rejections:
    # 1. Invalid signed LEB128 unused upper bits in 5-byte i32.const.
    bad_sleb_body = b"\x00\x41\x80\x80\x80\x80\x10\x1a\x0b"
    bad_sleb = (
        b"\x00asm\x01\x00\x00\x00"
        + section(1, b"\x01\x60\x00\x00")
        + section(3, b"\x01\x00")
        + section(10, vector([leb(len(bad_sleb_body)) + bad_sleb_body]))
    )
    file.write_bytes(bad_sleb)
    assert not run(file, success=False)["ok"]

    # 2. Stray `else` outside `if`.
    bad_else_body = b"\x00\x05\x0b"
    bad_else = (
        b"\x00asm\x01\x00\x00\x00"
        + section(1, b"\x01\x60\x00\x00")
        + section(3, b"\x01\x00")
        + section(10, vector([leb(len(bad_else_body)) + bad_else_body]))
    )
    file.write_bytes(bad_else)
    assert not run(file, success=False)["ok"]

    # 3. Non-zero reserved byte on 0xfc memory.fill (sub=11).
    bad_fc_body = b"\x00\x41\x00\x41\x00\x41\x00\xfc\x0b\x01\x0b"
    bad_fc = (
        b"\x00asm\x01\x00\x00\x00"
        + section(1, b"\x01\x60\x00\x00")
        + section(3, b"\x01\x00")
        + section(10, vector([leb(len(bad_fc_body)) + bad_fc_body]))
    )
    file.write_bytes(bad_fc)
    assert not run(file, success=False)["ok"]

    # 4. Reserved SIMD 0xfd opcode (sub=154).
    bad_fd_body = b"\x00\xfd" + leb(154) + b"\x0b"
    bad_fd = (
        b"\x00asm\x01\x00\x00\x00"
        + section(1, b"\x01\x60\x00\x00")
        + section(3, b"\x01\x00")
        + section(10, vector([leb(len(bad_fd_body)) + bad_fd_body]))
    )
    file.write_bytes(bad_fd)
    assert not run(file, success=False)["ok"]

    # 5. Out-of-order standard sections (function before type).
    bad_order = b"\x00asm\x01\x00\x00\x00" + section(3, b"\x00") + section(1, b"\x00")
    file.write_bytes(bad_order)
    assert not run(file, success=False)["ok"]

    # 6. All 8 valid Wasm 2.0 element segment encodings (flags 0..7) referencing function 0.
    empty_body = b"\x00\x0b"
    elem_base = (
        b"\x00asm\x01\x00\x00\x00"
        + section(1, b"\x01\x60\x00\x00")
        + section(3, b"\x01\x00")
        + section(4, b"\x01\x70\x00\x01")
    )
    elem_code = section(10, vector([leb(len(empty_body)) + empty_body]))
    elem_payloads = [
        b"\x00\x41\x00\x0b\x01\x00",                    # flags 0: active table 0, funcidx
        b"\x01\x00\x01\x00",                            # flags 1: passive, elemkind=0x00, funcidx
        b"\x02\x00\x41\x00\x0b\x00\x01\x00",            # flags 2: active explicit table, elemkind=0x00, funcidx
        b"\x03\x00\x01\x00",                            # flags 3: declarative, elemkind=0x00, funcidx
        b"\x04\x41\x00\x0b\x01\xd2\x00\x0b",            # flags 4: active table 0, expr
        b"\x05\x70\x01\xd2\x00\x0b",                    # flags 5: passive, reftype=funcref, expr
        b"\x06\x00\x41\x00\x0b\x70\x01\xd2\x00\x0b",    # flags 6: active explicit table, reftype=funcref, expr
        b"\x07\x70\x01\xd2\x00\x0b",                    # flags 7: declarative, reftype=funcref, expr
    ]
    expected_code_weight = len(leb(len(empty_body)) + empty_body)
    for flag_id, ep in enumerate(elem_payloads):
        file.write_bytes(elem_base + section(9, b"\x01" + ep) + elem_code)
        res = run(file)
        rows = {row["index"]: row for row in res["top_retained"]}
        assert 0 in rows and rows[0]["entry_kind"] == "address_taken", (flag_id, res)
        assert rows[0]["retained_bytes"] == expected_code_weight, (flag_id, res)

    # 7. Invalid elemkind (0x70 instead of 0x00) for flags 1, and invalid reftype (0x7f) for flags 5.
    file.write_bytes(elem_base + section(9, b"\x01\x01\x70\x01\x00") + elem_code)
    assert not run(file, success=False)["ok"]
    file.write_bytes(elem_base + section(9, b"\x01\x05\x7f\x01\xd2\x00\x0b") + elem_code)
    assert not run(file, success=False)["ok"]

    # 8. Invalid type form, invalid memory limits, datacount/data mismatch, and invalid negative blocktype.
    file.write_bytes(b"\x00asm\x01\x00\x00\x00" + section(1, b"\x01\x5f\x00\x00"))
    assert not run(file, success=False)["ok"]
    file.write_bytes(b"\x00asm\x01\x00\x00\x00" + section(5, b"\x01\x02\x01"))
    assert not run(file, success=False)["ok"]
    file.write_bytes(b"\x00asm\x01\x00\x00\x00" + section(12, b"\x02") + section(11, b"\x01\x01\x00"))
    assert not run(file, success=False)["ok"]
    bad_bt_body = b"\x00\x02\x7a\x0b\x0b"
    file.write_bytes(
        b"\x00asm\x01\x00\x00\x00"
        + section(1, b"\x01\x60\x00\x00")
        + section(3, b"\x01\x00")
        + section(10, vector([leb(len(bad_bt_body)) + bad_bt_body]))
    )
    assert not run(file, success=False)["ok"]

    # 9. `data.drop 0` requires a datacount section (Wasm 2.0 binary module syntax).
    data_drop_body = b"\x00\xfc\x09\x00\x0b"
    data_drop_no_dc = (
        b"\x00asm\x01\x00\x00\x00"
        + section(1, b"\x01\x60\x00\x00")
        + section(3, b"\x01\x00")
        + section(10, vector([leb(len(data_drop_body)) + data_drop_body]))
        + section(11, b"\x01\x01\x00")
    )
    file.write_bytes(data_drop_no_dc)
    assert not run(file, success=False)["ok"]
    data_drop_with_dc = (
        b"\x00asm\x01\x00\x00\x00"
        + section(1, b"\x01\x60\x00\x00")
        + section(3, b"\x01\x00")
        + section(12, b"\x01")
        + section(10, vector([leb(len(data_drop_body)) + data_drop_body]))
        + section(11, b"\x01\x01\x00")
    )
    file.write_bytes(data_drop_with_dc)
    assert run(file)["ok"] is True

print("diag wasm-size: sections, exact cut, cycles, multiple roots, diff, all 8 element forms, malformed input, strict Wasm 2.0 and 25 graph oracles PASS")
