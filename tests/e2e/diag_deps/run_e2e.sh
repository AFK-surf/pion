#!/bin/sh
# E2E: `pionc diag deps` (SPEC.md §6.1) and PE32+ support of `diag native-size`.
#  - synthetic ELF64 (dynamic + static), PE32+ x64 / ARM64 (imports, delay
#    imports, COFF symbols) and Mach-O 64 from gen_bins.py: exact `needed`,
#    `interp`, machine, `glibc_max`, and every gate (--allow, --allow-system,
#    --max-glibc, --static) with its exit status and stable JSON;
#  - a real host build passes `--allow-system` (and `--max-glibc` on Linux).
set -eu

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

python3 "$HERE/gen_bins.py" "$TMP_DIR"

# deps_case <expect_rc> <python assertion on d> <args...>
deps_case() {
  want_rc="$1"
  check="$2"
  shift 2
  set +e
  out="$("$PIONC" diag deps --json "$@" 2>/dev/null)"
  rc=$?
  set -e
  [ "$rc" = "$want_rc" ] || fail "diag deps $* -> rc $rc (want $want_rc): $out"
  printf '%s' "$out" | python3 -c "import json, sys; d = json.load(sys.stdin); assert $check, d" ||
    fail "diag deps $*: $out"
}

E="$TMP_DIR/elf_dyn"
deps_case 0 'd["ok"] and d["format"] == "elf64" and d["machine"] == "x86_64" and d["interp"] == "/lib64/ld-linux-x86-64.so.2" and d["needed"] == ["libc.so.6", "libm.so.6"] and d["glibc_max"] == "2.28" and "GLIBC_PRIVATE" in d["glibc_versions"] and not d["static"] and d["violations"] == []' "$E"
deps_case 0 'd["ok"]' "$E" --max-glibc 2.28 --allow-system
deps_case 1 'd["code"] == "E_DIAG_DEPS_GATE" and [v["kind"] for v in d["violations"]] == ["glibc_too_new"] and d["violations"][0]["subject"] == "GLIBC_2.28"' "$E" --max-glibc 2.27
deps_case 0 'd["ok"]' "$E" --max-glibc 2.28.0
deps_case 1 '[(v["kind"], v["subject"]) for v in d["violations"]] == [("not_allowed", "libm.so.6")]' "$E" --allow libc.so.6
deps_case 0 'd["ok"]' "$E" --allow 'libc.so.*,libm.so.?'
deps_case 1 '[v["kind"] for v in d["violations"]] == ["not_static"]' "$E" --static
deps_case 0 'd["ok"] and d["static"] and d["machine"] == "aarch64" and d["needed"] == [] and d["interp"] is None' "$TMP_DIR/elf_static" --static --allow-system --max-glibc 2.17
for p in pe_x64.exe:x86_64 pe_arm64.exe:arm64; do
  f="${p%%:*}"
  m="${p#*:}"
  deps_case 0 "d['format'] == 'pe32+' and d['machine'] == '$m' and d['needed'] == ['KERNEL32.dll', 'WS2_32.dll', 'USER32.dll']" "$TMP_DIR/$f" --allow-system
  deps_case 1 "[(v['kind'], v['subject']) for v in d['violations']] == [('not_allowed', 'WS2_32.dll'), ('not_allowed', 'USER32.dll')]" "$TMP_DIR/$f" --allow kernel32.DLL
  deps_case 1 "[v['kind'] for v in d['violations']] == ['not_static']" "$TMP_DIR/$f" --static
done
deps_case 0 'd["format"] == "macho64" and d["machine"] == "arm64" and d["needed"] == ["/usr/lib/libSystem.B.dylib", "/usr/lib/libfoo.1.dylib"]' "$TMP_DIR/macho"
deps_case 1 '[(v["kind"], v["subject"]) for v in d["violations"]] == [("not_allowed", "/usr/lib/libfoo.1.dylib")]' "$TMP_DIR/macho" --allow-system
deps_case 0 'd["ok"]' "$TMP_DIR/macho" --allow-system --allow libfoo.1.dylib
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
# --allow-system compares the whole DT_NEEDED string: a path is not a system library.
deps_case 1 'd["violations"] == [{"kind": "not_allowed", "subject": "/tmp/evil/libc.so.6", "detail": "not in --allow / --allow-system"}]' "$TMP_DIR/elf_needed_path" --allow-system
# The size gate only passes executables it can read; --diff needs symbols.
for args in "--max-bytes 1000 $TMP_DIR/not_a_binary.txt" "--max-bytes 100000 --diff $TMP_DIR/no_such_old $TMP_DIR/elf_static" "--diff $TMP_DIR/no_such_old $TMP_DIR/pe_x64.exe"; do
  set +e
  # shellcheck disable=SC2086
  OUT="$("$PIONC" diag native-size --json $args 2>&1)"
  RC=$?
  set -e
  [ "$RC" = 1 ] && printf '%s' "$OUT" | grep -q '"ok":false' || fail "native-size $args: rc=$RC $OUT"
done
python3 "$HERE/mutate.py" "$PIONC" "$TMP_DIR" || fail "diag mutation test"
# Structural mutations of real executables against readelf (Linux hosts with
# readelf and a C compiler; a spread sample here, every variant locally).
python3 "$HERE/diff_readelf.py" "$PIONC" "$TMP_DIR/diffre" "${PION_DIAG_DIFF_N:-400}" || fail "diag deps vs readelf"
python3 "$HERE/diff_objdump_pe.py" "$PIONC" "$TMP_DIR/diffpe" "$TMP_DIR/pe_x64.exe" || fail "diag deps vs objdump (PE)"
echo "[PASS] malformed ELF / Mach-O / PE inputs fail closed"

NS="$("$PIONC" diag native-size --json "$TMP_DIR/pe_x64.exe")"
printf '%s' "$NS" | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"] and d["format"] == "pe32+" and d["symbol_bounds"] == "next_symbol", d
assert d["text_bytes"] == 256 and d["attributed_code_bytes"] == 256, d
assert [(s["name"], s["bytes"]) for s in d["top_symbols"]] == [("aux_fn", 128), ("helper_function_long_name", 64), ("main", 64)], d
' || fail "native-size PE: $NS"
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
[ "$RC2" = 1 ] && printf '%s' "$OUT2" | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"] is False and d["code"] == "E_DIAG_SIZE_BUDGET" and d["analysis"] == "unavailable" and d["max_bytes"] == 10 and d["total_bytes"] > 10, d
' || fail "--max-bytes on a stripped ELF: rc=$RC2 $OUT2"
[ "$RC3" = 1 ] && printf '%s' "$ERR3" | grep -q "^error\[E_DIAG_SIZE_BUDGET\]: .* is $PE_SIZE bytes, over --max-bytes 10" || fail "--max-bytes text: $ERR3"
echo "[PASS] diag native-size --max-bytes gate (symbols present and stripped)"

# A real host executable passes the system-only gate.
mkdir -p "$TMP_DIR/app"
printf 'fn main(w : World) -> Unit {\n  io_println(w, "hi")\n}\n' > "$TMP_DIR/app/main.pion"
"$PIONC" build -o "$TMP_DIR/app/hi" "$TMP_DIR/app/main.pion"
# `.exe` first: MSYS2's `test -f hi` is also true when only hi.exe exists.
BIN="$TMP_DIR/app/hi.exe"
[ -f "$BIN" ] || BIN="$TMP_DIR/app/hi"
HOST_JSON="$("$PIONC" diag deps --json --allow-system "$BIN")" || fail "host build vs --allow-system: $HOST_JSON"
printf '%s' "$HOST_JSON" | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"] and len(d["needed"]) >= 1, d
if d["format"] == "elf64":
    assert d["glibc_max"] is None or d["glibc_max"].count(".") >= 1, d
' || fail "host deps: $HOST_JSON"
case "$(printf '%s' "$HOST_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["format"])')" in
  pe32+) "$PIONC" diag native-size --json "$BIN" >/dev/null || fail "native-size on a MinGW PE build" ;;
esac
echo "[PASS] host executable: $(printf '%s' "$HOST_JSON" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["format"], d["machine"], ",".join(d["needed"]), d["glibc_max"] or "")')"
echo "[SUMMARY] diag_deps: all sections PASS"
