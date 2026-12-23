#!/bin/sh
# E2E: `pionc diag deps` (SPEC.md §6.1) and PE32+ support of `diag native-size`.
#  - synthetic ELF64 (dynamic + static), PE32+ x64 / ARM64 (imports, delay
#    imports, COFF symbols) and Mach-O 64 from gen_bins.py: exact `needed`,
#    `interp`, machine, `glibc_max`, and every gate (--allow, --allow-system,
#    --max-glibc, --static) with its exit status and stable JSON;
#  - a real host build passes `--allow-system` (and `--max-glibc` on Linux).
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(cd "$(dirname "$PIONC")" && pwd)/$(basename "$PIONC")" ;;
esac
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pion_diag_deps.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# Synthetic ELF/Mach-O/PE fixtures, readelf/objdump differentials and mutation
# tests depend only on pionc's binary parsers; move them to Linux and the daily
# macOS backstop. The merge queue keeps the host executable gate and std C glue
# attribution (native-size).
RUN_FORMAT=1
RUN_HOST=1
if [ "$(uname -s)" = Darwin ]; then
  if [ "${PION_OFFLOAD_ONLY:-0}" = 1 ]; then
    RUN_HOST=0
  elif [ "${PION_DIAG_DEPS_ALL:-0}" != 1 ]; then
    RUN_FORMAT=0
  fi
fi

# Generate the shared inputs once. The host builds use a separate directory.
FIXTURES="$TMP_DIR"
if [ "$RUN_FORMAT" = 1 ]; then
  python3 -S "$HERE/gen_bins.py" "$FIXTURES"
fi

format_cases() {
TMP_DIR="$FIXTURES"

E="$TMP_DIR/elf_dyn"
python3 -S - "$PIONC" "$TMP_DIR" <<'PYEOF' || fail "diag deps format/gate cases"
import json, os, subprocess, sys

pionc, tmp = sys.argv[1], sys.argv[2]
E = os.path.join(tmp, "elf_dyn")

def deps_case(want_rc, check, *args):
    r = subprocess.run([pionc, "diag", "deps", "--json", *args], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    if r.returncode != want_rc:
        raise SystemExit(f"diag deps {' '.join(args)} -> rc {r.returncode} (want {want_rc}): {r.stdout}")
    d = json.loads(r.stdout)
    if not check(d):
        raise SystemExit(f"diag deps {' '.join(args)}: {r.stdout}")

V = lambda d: [(v["kind"], v["subject"]) for v in d["violations"]]
deps_case(0, lambda d: d["ok"] and d["format"] == "elf64" and d["machine"] == "x86_64" and d["interp"] == "/lib64/ld-linux-x86-64.so.2" and d["needed"] == ["libc.so.6", "libm.so.6"] and d["glibc_max"] == "2.28" and "GLIBC_PRIVATE" in d["glibc_versions"] and not d["static"] and d["violations"] == [], E)
deps_case(0, lambda d: d["ok"], E, "--max-glibc", "2.28", "--allow-system")
deps_case(1, lambda d: d["code"] == "E_DIAG_DEPS_GATE" and [v["kind"] for v in d["violations"]] == ["glibc_too_new"] and d["violations"][0]["subject"] == "GLIBC_2.28", E, "--max-glibc", "2.27")
deps_case(0, lambda d: d["ok"], E, "--max-glibc", "2.28.0")
deps_case(1, lambda d: V(d) == [("not_allowed", "libm.so.6")], E, "--allow", "libc.so.6")
deps_case(0, lambda d: d["ok"], E, "--allow", "libc.so.*,libm.so.?")
deps_case(1, lambda d: [v["kind"] for v in d["violations"]] == ["not_static"], E, "--static")
deps_case(0, lambda d: d["ok"] and d["static"] and d["machine"] == "aarch64" and d["needed"] == [] and d["interp"] is None, os.path.join(tmp, "elf_static"), "--static", "--allow-system", "--max-glibc", "2.17")
for f, m in (("pe_x64.exe", "x86_64"), ("pe_arm64.exe", "arm64")):
    p = os.path.join(tmp, f)
    deps_case(0, lambda d, m=m: d["format"] == "pe32+" and d["machine"] == m and d["needed"] == ["KERNEL32.dll", "WS2_32.dll", "USER32.dll"], p, "--allow-system")
    deps_case(1, lambda d: V(d) == [("not_allowed", "WS2_32.dll"), ("not_allowed", "USER32.dll")], p, "--allow", "kernel32.DLL")
    deps_case(1, lambda d: [v["kind"] for v in d["violations"]] == ["not_static"], p, "--static")
macho = os.path.join(tmp, "macho")
deps_case(0, lambda d: d["format"] == "macho64" and d["machine"] == "arm64" and d["needed"] == ["/usr/lib/libSystem.B.dylib", "/usr/lib/libfoo.1.dylib"], macho)
deps_case(1, lambda d: V(d) == [("not_allowed", "/usr/lib/libfoo.1.dylib")], macho, "--allow-system")
deps_case(0, lambda d: d["ok"], macho, "--allow-system", "--allow", "libfoo.1.dylib")
# kind, sorted glibc versions, minimum OS versions, the --max-macos gate.
deps_case(0, lambda d: d["kind"] == "exe" and d["glibc_versions"] == ["GLIBC_2.3.4", "GLIBC_2.17", "GLIBC_2.28", "GLIBC_PRIVATE"] and d["min_os"] is None, E)
deps_case(1, lambda d: d["kind"] == "shared" and not d["static"] and [v["kind"] for v in d["violations"]] == ["not_static"], os.path.join(tmp, "elf_shared"), "--static")
deps_case(0, lambda d: d["kind"] == "pie" and d["platform"] == "macos" and d["min_os"] == "11.0", os.path.join(tmp, "macho_minos11"), "--max-macos", "11.0")
deps_case(1, lambda d: V(d) == [("macos_too_new", "minos 11.0")], os.path.join(tmp, "macho_minos11"), "--max-macos", "10.15")
deps_case(0, lambda d: d["kind"] == "exe" and d["platform"] == "console" and d["min_os"] == "6.0", os.path.join(tmp, "pe_x64.exe"))
# Every gate where its field cannot be read (SPEC.md §6.1).
for g in (["--allow", "x"], ["--allow-system"], ["--max-glibc", "2.17"], ["--max-macos", "11.0"], ["--static"]):
    deps_case(1, lambda d: d["code"] == "E_DIAG_DEPS_FORMAT", os.path.join(tmp, "truncated"), *g)
deps_case(0, lambda d: d["needed"] == [] and d["ok"], os.path.join(tmp, "elf_static"), "--allow", "x", "--allow-system")
deps_case(1, lambda d: d["needed"] == ["libc.so.6", "libm.so.6"] and V(d) == [("not_allowed", "libm.so.6")], os.path.join(tmp, "elf_filter"), "--allow", "libc.so.6")
deps_case(0, lambda d: d["needed"] == [] and d["ok"], os.path.join(tmp, "macho_noversion"), "--allow", "x", "--allow-system")
deps_case(0, lambda d: d["needed"] == [] and d["ok"], os.path.join(tmp, "pe_noimports.exe"), "--allow", "x", "--allow-system")
deps_case(0, lambda d: d["glibc_versions"] == [] and d["needed"] == ["libc.so.6", "libm.so.6"] and d["ok"], os.path.join(tmp, "elf_noverneed"), "--max-glibc", "2.17")
deps_case(0, lambda d: d["ok"], os.path.join(tmp, "elf_static"), "--max-glibc", "2.17")
deps_case(1, lambda d: V(d) == [("not_applicable", "--max-glibc")], os.path.join(tmp, "macho_minos11"), "--max-glibc", "2.17")
deps_case(1, lambda d: V(d) == [("not_applicable", "--max-glibc")], os.path.join(tmp, "pe_x64.exe"), "--max-glibc", "2.17")
deps_case(1, lambda d: V(d) == [("not_applicable", "--max-macos")], E, "--max-macos", "10.15")
deps_case(1, lambda d: V(d) == [("not_applicable", "--max-macos")], os.path.join(tmp, "pe_x64.exe"), "--max-macos", "10.15")
deps_case(0, lambda d: d["platform"] == "macos" and d["min_os"] == "10.13", os.path.join(tmp, "macho_vmin_macos"), "--max-macos", "10.13")
deps_case(1, lambda d: V(d) == [("macos_too_new", "minos 10.13")], os.path.join(tmp, "macho_vmin_macos"), "--max-macos", "10.12")
deps_case(0, lambda d: d["platform"] == "macos" and d["min_os"] == "11.0" and d["platforms"] == [{"platform": "macos", "min_os": "11.0"}, {"platform": "maccatalyst", "min_os": "14.0"}], os.path.join(tmp, "macho_zippered"), "--max-macos", "11.0")
deps_case(1, lambda d: V(d) == [("macos_too_new", "minos 11.0")], os.path.join(tmp, "macho_zippered"), "--max-macos", "10.15")
for f in ("macho_catalyst", "macho_ios", "macho_noversion", "macho"):
    deps_case(1, lambda d: V(d) == [("macos_too_new", "minos unknown")], os.path.join(tmp, f), "--max-macos", "99.0")
deps_case(1, lambda d: [v["kind"] for v in d["violations"]] == ["not_static"] and d["violations"][0]["subject"].endswith("macho_minos11"), os.path.join(tmp, "macho_minos11"), "--static")
for f in ("bad_macho_two_macos", "bad_macho_build_and_min"):
    deps_case(1, lambda d: d["code"] == "E_DIAG_DEPS_FORMAT", os.path.join(tmp, f))
# --allow-system compares the whole DT_NEEDED string: a path is not a system library.
deps_case(1, lambda d: d["violations"] == [{"kind": "not_allowed", "subject": "/tmp/evil/libc.so.6", "detail": "not in --allow / --allow-system"}], os.path.join(tmp, "elf_needed_path"), "--allow-system")
PYEOF
set +e
out="$("$PIONC" diag deps --json "$TMP_DIR/truncated")"
rc=$?
set -e
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q '"code":"E_DIAG_DEPS_FORMAT"' || fail "truncated: rc=$rc $out"
out="$("$PIONC" diag deps --json --max-glibc two "$E" || true)"
printf '%s' "$out" | grep -q '"code":"E_DIAG_DEPS_USAGE"' || fail "bad --max-glibc: $out"
TXT_ERR="$("$PIONC" diag deps --max-glibc 2.17 "$E" 2>&1 >/dev/null || true)"
printf '%s' "$TXT_ERR" | grep -q '^error\[E_DIAG_DEPS_GATE\]: glibc_too_new: GLIBC_2.28' || fail "text gate: $TXT_ERR"
echo "[PASS] diag deps: ELF64 / PE32+ x64+ARM64 / Mach-O parsing and gates"

# Malformed inputs (review regressions): a format error, never a panic, and
# never a gate passed on input that could not be read.
for f in bad_macho_short_dylib bad_macho_sizeofcmds bad_pe_opt0.exe bad_pe_opt2.exe bad_elf_verneednum bad_elf_interp bad_pe_dirs_past_opt.exe \
  bad_elf_verneednum0 bad_elf_verneednum_missing bad_elf_vn_next bad_elf_vna_next bad_elf_two_interp bad_elf_empty_interp \
  bad_elf_strsz bad_elf_dup_strtab bad_pe_sec_eof.exe bad_pe_empty_dll.exe; do
  set +e
  OUT="$("$PIONC" diag deps --json --allow-system --max-glibc 2.28 "$TMP_DIR/$f" 2>&1)"
  RC=$?
  set -e
  [ "$RC" = 1 ] && printf '%s' "$OUT" | grep -q '"code":"E_DIAG_DEPS_FORMAT"' || fail "malformed $f: rc=$RC $OUT"
done
for f in bad_pe_opt0.exe bad_pe_opt2.exe bad_pe_sec_eof.exe bad_pe_strtab.exe bad_pe_imagebase.exe; do
  set +e
  OUT="$("$PIONC" diag native-size --json "$TMP_DIR/$f" 2>&1)"
  RC=$?
  set -e
  [ "$RC" = 1 ] && printf '%s' "$OUT" | grep -q '"ok":false' || fail "native-size malformed $f: rc=$RC $OUT"
done
# The size gate only passes executables it can read; --diff needs symbols.
for args in "--max-bytes 1000 $TMP_DIR/not_a_binary.txt" "--max-bytes 100000 --diff $TMP_DIR/no_such_old $TMP_DIR/elf_static" "--diff $TMP_DIR/no_such_old $TMP_DIR/pe_x64.exe"; do
  set +e
  # shellcheck disable=SC2086
  OUT="$("$PIONC" diag native-size --json $args 2>&1)"
  RC=$?
  set -e
  [ "$RC" = 1 ] && printf '%s' "$OUT" | grep -q '"ok":false' || fail "native-size $args: rc=$RC $OUT"
done
# Structural mutations of real executables against readelf (Linux hosts with
# readelf and a C compiler; a spread sample here, every variant locally).
python3 -S "$HERE/diff_readelf.py" "$PIONC" "$TMP_DIR/diffre" "${PION_DIAG_DIFF_N:-400}" || fail "diag deps vs readelf"
python3 -S "$HERE/diff_objdump_pe.py" "$PIONC" "$TMP_DIR/diffpe" "$TMP_DIR/pe_x64.exe" || fail "diag deps vs objdump (PE)"
echo "[PASS] malformed ELF / Mach-O / PE inputs fail closed"

NS="$("$PIONC" diag native-size --json "$TMP_DIR/pe_x64.exe")"
printf '%s' "$NS" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"] and d["format"] == "pe32+" and d["symbol_bounds"] == "next_symbol", d
assert d["text_bytes"] == 256 and d["attributed_code_bytes"] == 256, d
assert [(s["name"], s["bytes"]) for s in d["top_symbols"]] == [("aux_fn", 128), ("helper_function_long_name", 64), ("main", 64)], d
' || fail "native-size PE: $NS"
printf '%s' "$NS" | grep -q '"analysis":"full"' || fail "native-size PE analysis kind: $NS"
# A PE without a COFF symbol table (every Zig link): sections only, partial, with the reason.
NS2="$("$PIONC" diag native-size --json "$TMP_DIR/pe_nosym.exe")" || fail "native-size PE without symbols: $NS2"
printf '%s' "$NS2" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"] and d["analysis"] == "partial" and "COFF symbol table" in d["reason"] and d["packages"] == [] and d["text_bytes"] == 256, d
' || fail "native-size PE without symbols: $NS2"
# Failures carry a stable code: an unreadable file vs an executable without symbols.
OUT="$("$PIONC" diag native-size --json "$TMP_DIR/not_a_binary.txt" 2>&1 || true)"
printf '%s' "$OUT" | grep -q '"code":"E_DIAG_NATIVE_FORMAT"' || fail "native-size non-binary code: $OUT"
OUT="$("$PIONC" diag native-size --json "$TMP_DIR/elf_static" 2>&1 || true)"
printf '%s' "$OUT" | grep -q '"code":"E_DIAG_NATIVE_NO_SYMBOLS"' || fail "native-size stripped code: $OUT"
OUT="$("$PIONC" diag native-size --json --top x "$TMP_DIR/pe_x64.exe" 2>&1 || true)"
printf '%s' "$OUT" | grep -q '"code":"E_DIAG_NATIVE_USAGE"' || fail "native-size usage code: $OUT"
echo "[PASS] diag native-size reads PE32+ sections and COFF symbols"

# Size budget (`--max-bytes`), with and without a symbol table.
PE_SIZE="$(wc -c < "$TMP_DIR/pe_x64.exe" | tr -d ' ')"
"$PIONC" diag native-size --json --max-bytes "$PE_SIZE" "$TMP_DIR/pe_x64.exe" | grep -q "^{\"ok\":true,\"max_bytes\":$PE_SIZE,\"format\":\"pe32+\"" || fail "--max-bytes at the limit"
set +e
OUT="$("$PIONC" diag native-size --json --max-bytes "$((PE_SIZE - 1))" "$TMP_DIR/pe_x64.exe")"
RC=$?
OUT2="$("$PIONC" diag native-size --json --max-bytes 10 "$TMP_DIR/elf_static")"
RC2=$?
ERR3="$("$PIONC" diag native-size --max-bytes 10 "$TMP_DIR/pe_x64.exe" 2>&1 >/dev/null)"
RC3=$?
set -e
[ "$RC" = 1 ] && printf '%s' "$OUT" | grep -q '^{"ok":false,"code":"E_DIAG_SIZE_BUDGET"' || fail "--max-bytes over budget: rc=$RC $OUT"
[ "$RC2" = 1 ] && printf '%s' "$OUT2" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"] is False and d["code"] == "E_DIAG_SIZE_BUDGET" and d["analysis"] == "unavailable" and d["max_bytes"] == 10 and d["total_bytes"] > 10, d
' || fail "--max-bytes on a stripped ELF: rc=$RC2 $OUT2"
[ "$RC3" = 1 ] && printf '%s' "$ERR3" | grep -q "^error\[E_DIAG_SIZE_BUDGET\]: .* is $PE_SIZE bytes, over --max-bytes 10" || fail "--max-bytes text: $ERR3"
echo "[PASS] diag native-size --max-bytes gate (symbols present and stripped)"

python3 -S "$HERE/mutate.py" "$PIONC" "$FIXTURES" || fail "diag mutation test"
}

host_cases() {
# A real host executable passes the system-only gate.
mkdir -p "$TMP_DIR/app"
printf 'fn main(w : World) -> Unit {\n  io_println(w, "hi")\n}\n' > "$TMP_DIR/app/main.pion"
"$PIONC" build -o "$TMP_DIR/app/hi" "$TMP_DIR/app/main.pion"
# `.exe` first: MSYS2's `test -f hi` is also true when only hi.exe exists.
BIN="$TMP_DIR/app/hi.exe"
[ -f "$BIN" ] || BIN="$TMP_DIR/app/hi"
HOST_JSON="$("$PIONC" diag deps --json --allow-system "$BIN")" || fail "host build vs --allow-system: $HOST_JSON"
printf '%s' "$HOST_JSON" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"] and len(d["needed"]) >= 1, d
if d["format"] == "elf64":
    assert d["glibc_max"] is None or d["glibc_max"].count(".") >= 1, d
' || fail "host deps: $HOST_JSON"
case "$(printf '%s' "$HOST_JSON" | python3 -S -c 'import json,sys; print(json.load(sys.stdin)["format"])')" in
  pe32+) "$PIONC" diag native-size --json "$BIN" >/dev/null || fail "native-size on a MinGW PE build" ;;
esac
echo "[PASS] host executable: $(printf '%s' "$HOST_JSON" | python3 -S -c 'import json,sys; d=json.load(sys.stdin); print(d["format"], d["machine"], ",".join(d["needed"]), d["glibc_max"] or "")')"

# native-size places the standard library's C glue (std/<pkg>/csrc) under
# `<pkg> (native)`, never `<runtime>` / `<root>` / `<external>` (Linux and
# macOS hosts: std/fetch's TLS builds there without extra libraries).
case "$(uname -s)" in
  Linux|Darwin)
    ROOT_DIR="$(CDPATH= cd -- "$HERE/../../.." && pwd)"
    mkdir -p "$TMP_DIR/glue"
    printf '[package]\nname = "glue"\nversion = "0.1.0"\n\n[dependencies]\nproc = { path = "%s/std/proc" }\nfetch = { path = "%s/std/fetch" }\n' "$ROOT_DIR" "$ROOT_DIR" > "$TMP_DIR/glue/pion.toml"
    cat > "$TMP_DIR/glue/main.pion" <<'PIONEOF'
import "proc"
import "fetch"

fn pick(args : Array[String], i : Int) -> String {
  if i < args.length() { args[i] } else { pick(args, i - args.length()) }
}

fn main(w : World) -> Unit {
  let args = world_args(w)
  // A closure of the program's own package (it calls a private function, so it
  // is not content-named).
  let picks : Array[(Int) -> String] = [fn(i : Int) -> String { pick(args, i) }]
  if args.length() > 2 {
    io_println(w, picks[0](7))
    match fetch::get(w, args[1]) {
      Ok(r) => io_println(w, r.status.to_string())
      Err(e) => io_println(w, e.to_string())
    }
    match proc::child_spawn(w, [args[2]], proc::spawn_options()) {
      Ok(_) => io_println(w, "spawned")
      Err(_) => io_println(w, "spawn failed")
    }
  }
}
PIONEOF
    "$PIONC" build --release -o "$TMP_DIR/glue/glue" "$TMP_DIR/glue" || fail "std glue app build"
    "$PIONC" diag native-size --json --top 100000 "$TMP_DIR/glue/glue" > "$TMP_DIR/glue/ns.json" || fail "native-size of the std glue app"
    python3 -S - "$TMP_DIR/glue/ns.json" "$ROOT_DIR/std" <<'PYEOF' || fail "std C glue attribution"
import json, os, re, sys
d = json.load(open(sys.argv[1]))
# Every function name std/<pkg>/csrc defines (column-0 definitions).
names = {}
for pkg in os.listdir(sys.argv[2]):
    cdir = os.path.join(sys.argv[2], pkg, "csrc")
    if not os.path.isdir(cdir):
        continue
    for f in os.listdir(cdir):
        if f.endswith((".c", ".m", ".h")):
            for line in open(os.path.join(cdir, f), errors="replace"):
                line = line.rstrip()
                if line and line[0] not in " \t#/*{}" and not line.endswith(";"):
                    m = re.match(r"[^(=;]*?([A-Za-z_][A-Za-z0-9_]*) *\(", line)
                    if m and m.group(1) not in ("if", "while", "for", "switch", "return", "sizeof"):
                        names.setdefault(m.group(1), set()).add(pkg)
def base(n):
    n = n.split(".")[0]
    m = re.match(r"__(.+?)_block_invoke", n)
    return m.group(1) if m else n
bad = [(s["pkg"], s["name"]) for s in d["top_symbols"]
       if s["pkg"] in ("<runtime>", "<root>", "<external>") and base(s["name"]) in names]
assert not bad, "std C glue outside its package: %s" % bad[:10]
pk = {p["pkg"]: p["code_bytes"] for p in d["packages"]}
# Only content-addressed closure bodies lack a unique defining package.
clo, shared = [], []
for s in d["top_symbols"]:
    name = s["name"]
    if "pion_clo_" in name:
        bucket = shared if re.fullmatch(r"pion_clo_h[0-9a-f]{32}", name) else clo
        bucket.append((s["pkg"], name))
assert shared and all(p == "<synthetic>" for p, _ in shared), shared
assert clo and not [c for c in clo if c[0].startswith("<")], "closures without their package: %s" % clo
assert any(p.startswith("fetch__") for p, _ in clo) and any(p == "glue" for p, _ in clo), clo
# (std/ioerr's C helpers are static inline: GCC may inline every copy.)
for want in ("proc (native)", "dial (native)", "tls (native)"):
    assert pk.get(want, 0) > 0, (want, pk)
print("[PASS] native-size: closures by defining package (%d), std C glue " % len(clo) + ", ".join("%s %d B" % (k, v) for k, v in sorted(pk.items()) if k.endswith("(native)")))
PYEOF
    ;;
esac
}

if [ "$RUN_FORMAT" = 1 ] && [ "$RUN_HOST" = 1 ]; then
  e2e_pair format_cases host_cases
elif [ "$RUN_FORMAT" = 1 ]; then
  format_cases
else
  host_cases
fi
echo "[SUMMARY] diag_deps: all sections PASS"
