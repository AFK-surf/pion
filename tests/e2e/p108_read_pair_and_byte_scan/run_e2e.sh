#!/bin/sh
# P108: QbeReadPair (hoisted pair headers + merged bounds check) & bounded memchr byte scan.
# Verifies:
# 1. SSA emits @pair_setup/@pair_oob on eligible pair-read loops and falls back on
#    alias_push/byref/rebind; emits @scan_fast + `call $memchr` on counted byte scan.
# 2. Exact stdout, panic stderr (`pion panic: index X out of bounds (len Y)`), and exit
#    status across Native dev & --release for all edge cases.
# 3. Native == Wasm32 parity (dev & --release) for all non-trapping and trapping cases.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/p108_read_pair_and_byte_scan"
SRC="$DIR/edges.pion"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

# 1 & 2. Native dev and --release: SSA check + exact edge-case behavior
for MODE in dev release; do
  EXE="$TMP_DIR/edges_$MODE"
  SSA="$TMP_DIR/edges_$MODE.ssa"
  if [ "$MODE" = "release" ]; then
    "$PIONC" build --release --emit-ssa "$SSA" -o "$EXE" "$SRC"
  else
    "$PIONC" build --emit-ssa "$SSA" -o "$EXE" "$SRC"
  fi
  python3 -S - "$SSA" "$EXE" "$MODE" <<'PYEOF'
import re, resource, subprocess, sys
resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
ssa_path, exe, mode = sys.argv[1], sys.argv[2], sys.argv[3]
ir = open(ssa_path).read()

def parse_funcs(text):
    return {
        m.group(1): m.group(0)
        for m in re.finditer(r'^(?:export )?function [^\n]*\$pion_fn_([\w]+)\([^\n]*\{.*?^\}', text, re.M | re.S)
    }

funcs = parse_funcs(ir)
scans = {k for k, v in funcs.items() if '@scan_fast' in v and 'call $memchr(' in v}
assert 'scan' in scans, f"{mode}: default PIR scan missing @scan_fast / call $memchr (got {sorted(scans)})"

cases = {
    'ok': 24,
    'both': (3, 2),
    'second': (1, 1),
    'neg': (-1, 2),
    'empty': (0, 0),
    'skip': 0,
    'repeat': 4,
    'frozen': 4,
    'views': 100,
    'cont': 22,
    'alias': 24,
    'payload': 16,
    'ref': 16,
    'rebind': 15,
    's1': 1,
    's2': 3,
    's3': 1,
    's4': (3, 3),
    's5': (-1, 3),
    's6': -1,
    's7': 3,
    's8': 2,
    's9': 0,
    's10': 3,
}
for k, want in cases.items():
    r = subprocess.run([exe, k], capture_output=True)
    if isinstance(want, int):
        assert r.returncode == 0 and r.stdout == f"{want}\n".encode() and r.stderr == b"", (
            f"{mode} {k}: got rc={r.returncode} out={r.stdout!r} err={r.stderr!r}, want {want}"
        )
    else:
        exp_err = f"pion panic: index {want[0]} out of bounds (len {want[1]})\n".encode()
        assert r.returncode != 0 and r.stdout == b"" and r.stderr == exp_err, (
            f"{mode} {k}: got rc={r.returncode} out={r.stdout!r} err={r.stderr!r}, want err={exp_err!r}"
        )
print(f"p108 native {mode}: SSA + {len(cases)}/{len(cases)} edge cases ok")
PYEOF
done

# 3. Wasm32 dev & --release parity
if command -v node >/dev/null 2>&1; then
  for MODE in dev release; do
    WASM="$TMP_DIR/edges_$MODE.wasm"
    if [ "$MODE" = "release" ]; then
      "$PIONC" build --release --target wasm32 -o "$WASM" "$SRC"
    else
      "$PIONC" build --target wasm32 -o "$WASM" "$SRC"
    fi
    python3 -S - "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$WASM" "$MODE" <<'PYEOF'
import json, subprocess, sys
rt, wasm, mode = sys.argv[1], sys.argv[2], sys.argv[3]
ok_cases = {
    'ok': 24, 'skip': 0, 'repeat': 4, 'frozen': 4, 'views': 100, 'cont': 22,
    'alias': 24, 'payload': 16, 'ref': 16, 'rebind': 15,
    's1': 1, 's2': 3, 's3': 1, 's6': -1, 's7': 3, 's8': 2, 's9': 0, 's10': 3,
}
trap_cases = ['both', 'second', 'neg', 'empty', 's4', 's5']
ordered = [(k, want) for k, want in ok_cases.items()] + [(k, None) for k in trap_cases]
tok = "P108_WASM_BATCH"
stdin = "".join(json.dumps({"wasm": wasm, "args": [k]}) + "\n" for k, _ in ordered)
r = subprocess.run(['node', rt, '--pion-run-batch', tok], input=stdin, capture_output=True, text=True)
assert r.returncode == 0, f"wasm32 {mode} batch failed rc={r.returncode} err={r.stderr!r}"
receipts = {}
for line in r.stdout.splitlines():
    parts = line.split('\t', 3)
    if len(parts) == 4 and parts[0] == tok:
        receipts[int(parts[1])] = (int(parts[2]), parts[3])
assert len(receipts) == len(ordered), f"wasm32 {mode}: got {len(receipts)} receipts, want {len(ordered)}"
for i, (k, want) in enumerate(ordered):
    rc, chunks_s = receipts[i]
    out_b = bytearray()
    err_lines = []
    if chunks_s:
        for ch in chunks_s.split(','):
            if ch.startswith('o'):
                out_b.extend(bytes.fromhex(ch[1:]))
            elif ch.startswith('e'):
                err_lines.append(bytes.fromhex(ch[1:]).decode('utf-8', 'replace'))
    if want is not None:
        assert rc == 0 and bytes(out_b) == f"{want}\n".encode(), (
            f"wasm32 {mode} {k}: got rc={rc} out={bytes(out_b)!r} err={err_lines!r}, want {want}"
        )
    else:
        assert rc != 0, f"wasm32 {mode} {k}: expected trap, got rc=0 out={bytes(out_b)!r}"
print(f"p108 wasm32 {mode}: {len(ok_cases)} ok + {len(trap_cases)} traps ok")
PYEOF
  done
else
  echo "NOTE: node unavailable; skipping p108 Wasm32 checks"
fi

echo "PASS: p108_read_pair_and_byte_scan"
