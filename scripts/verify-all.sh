#!/bin/sh
set -eu

export PATH="/opt/homebrew/bin:/usr/bin:/bin:$PATH"

_ORIG_PATH="$PATH"
_ORIG_SDKROOT_SET="${SDKROOT+1}"
_ORIG_SDKROOT="${SDKROOT-}"
_ORIG_CPATH_SET="${CPATH+1}"
_ORIG_CPATH="${CPATH-}"
_ORIG_LIBPATH_SET="${LIBRARY_PATH+1}"
_ORIG_LIBPATH="${LIBRARY_PATH-}"
_IS_E2E_ENTRY=0
for _arg in "$@"; do
  case "$_arg" in
    --e2e-only|--e2e-offloaded|--group) _IS_E2E_ENTRY=1; break ;;
  esac
done

# Bypass macOS /usr/bin/{cc,clang,ar,strip,ld,git} xcrun shims (~17ms/call)
# during bootstrap only: exporting SDKROOT disables prebuilt std-c-obj
# (compiler/src/cli/std_prebuilt.pion blocks SDKROOT and CPATH).
if [ "$(uname -s)" = "Darwin" ] && [ "$_IS_E2E_ENTRY" -eq 0 ]; then
  _xc_dirs=""
  for _xc_tool in clang git; do
    _xc_p="$(xcrun --find "$_xc_tool" 2>/dev/null || true)"
    if [ -n "$_xc_p" ]; then
      _xc_d="$(dirname -- "$_xc_p")"
      case ":$_xc_dirs:$PATH:" in
        *":$_xc_d:"*) ;;
        *) _xc_dirs="${_xc_dirs:+$_xc_dirs:}$_xc_d" ;;
      esac
    fi
  done
  if [ -n "$_xc_dirs" ]; then
    export PATH="$_xc_dirs:$PATH"
  fi
  if [ -z "${SDKROOT:-}" ]; then
    _xc_sdk="$(xcrun --show-sdk-path 2>/dev/null || true)"
    if [ -n "$_xc_sdk" ]; then
      export SDKROOT="$_xc_sdk"
    fi
  fi
fi

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT_DIR="$ROOT_DIR/out"

# Helper sub-commands invoked inside run-e2e-parallel.sh (each uses its own
# mktemp -d + PION_CACHE_DIR and writes nothing to shared out/ or source tree).
if [ "${1:-}" = "--group" ]; then
  GROUP="$2"
  PIONC2="${PIONC2:-$OUT_DIR/pionc2}"
  G_TMP=$(mktemp -d)
  trap 'rm -rf "$G_TMP"' EXIT
  export PION_CACHE_DIR="$G_TMP/cas"
  mkdir -p "$PION_CACHE_DIR"
  case "$GROUP" in
    std_tests)
      # Every std/<pkg> (scripts/std-pkgs.sh holds the exclusions and why).
      STD_UNIT=$(sh "$ROOT_DIR/scripts/std-pkgs.sh" unit-macos)
      STD_DOC=$(sh "$ROOT_DIR/scripts/std-pkgs.sh" doc-macos)
      # Stress knobs (std/proc's child_communicate loop among them): scripts/e2e-stress-env.sh.
      . "$ROOT_DIR/scripts/e2e-stress-env.sh"
      pion_e2e_stress_env
      # Overlap I/O-bound std/* unit tests (std/proc, std/dial, ...) with the
      # remaining unit tests, init scaffold, ioerr spec check, and doc --json
      # inside one python3 -S process (shared PION_CACHE_DIR: CAS uses flock +
      # atomic no-clobber rename + pin files).
      _PION_SH_HAD_SDKROOT="$_ORIG_SDKROOT_SET" \
      _PION_SH_VAL_SDKROOT="$_ORIG_SDKROOT" \
      _PION_SH_HAD_CPATH="$_ORIG_CPATH_SET" \
      _PION_SH_VAL_CPATH="$_ORIG_CPATH" \
      _PION_SH_HAD_LIBRARY_PATH="$_ORIG_LIBPATH_SET" \
      _PION_SH_VAL_LIBRARY_PATH="$_ORIG_LIBPATH" \
      python3 -S - "$ROOT_DIR" "$PIONC2" "$G_TMP" "$STD_UNIT" "$STD_DOC" <<'PYEOF'
import json
import os
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

root_dir, pionc2, g_tmp, std_unit_raw, std_doc_raw = sys.argv[1:6]
std_unit = std_unit_raw.replace("\r", "").split()
std_doc = std_doc_raw.replace("\r", "").split()
base_env = os.environ.copy()
# macOS /usr/bin/python3 is an xcrun shim that injects or rewrites SDKROOT,
# CPATH, and LIBRARY_PATH; restore the parent shell's exact values on Darwin so
# std-c-obj hits when unset and caller-supplied values survive verbatim.
for _k in ("SDKROOT", "CPATH", "LIBRARY_PATH"):
    _had = base_env.pop("_PION_SH_HAD_" + _k, "")
    _val = base_env.pop("_PION_SH_VAL_" + _k, "")
    if sys.platform == "darwin":
        if _had:
            base_env[_k] = _val
        else:
            base_env.pop(_k, None)

def run_cmd(cmd, extra_env=None):
    env = base_env if not extra_env else {**base_env, **extra_env}
    with tempfile.TemporaryFile() as out_f, tempfile.TemporaryFile() as err_f:
        rc = subprocess.run(cmd, env=env, stdin=subprocess.DEVNULL, stdout=out_f, stderr=err_f).returncode
        out_f.seek(0)
        err_f.seek(0)
        return rc, out_f.read().decode("utf-8", "replace"), err_f.read().decode("utf-8", "replace")

def parse_json_obj(text, label):
    try:
        data = json.loads(text)
    except ValueError as exc:
        raise RuntimeError(f"FAIL: {label} emitted invalid JSON: {exc}\n{text[:400]}")
    if not isinstance(data, dict):
        raise RuntimeError(f"FAIL: {label} expected JSON object\n{text[:400]}")
    return data

test_totals = {}

def check_test_pkg(pkg):
    extra = None
    cmd = [pionc2, "test", "--json", f"{root_dir}/{pkg}"]
    if pkg == "examples/text_stats":
        # PION_VERIFY_MONO_CANON=1: cross-unit shared-function ABI check (SPEC.md).
        cmd = [pionc2, "test", "--deps", "--json", f"{root_dir}/{pkg}"]
        extra = {"PION_STRICT_STUB": "1", "PION_VERIFY_MONO_CANON": "1"}
    elif pkg in ("std/tls", "std/fetch"):
        extra = {"PION_STRICT_STUB": "1"}
    rc, out, err = run_cmd(cmd, extra)
    lines = [f"pionc2 test --json {pkg} -> {out.rstrip()}"]
    if err:
        lines.append(err.rstrip())
    if rc != 0:
        raise RuntimeError("\n".join(lines) + f"\nFAIL: pionc2 test --json {pkg} failed (rc={rc})")
    data = parse_json_obj(out, f"pionc2 test --json {pkg}")
    if data.get("ok") is not True or data.get("failed") != 0:
        raise RuntimeError("\n".join(lines) + f"\nFAIL: pionc2 test --json {pkg} failed (rc={rc})")
    test_totals[pkg] = data["total"]
    if pkg == "std/regex":
        # std/regex: 15 tests, three of them linear-time ReDoS guards ((a?){n}a{n}, nested quantifiers, literal prefixes).
        tests = data.get("tests")
        passed = data.get("passed")
        if not isinstance(tests, list) or not isinstance(passed, int):
            raise RuntimeError("\n".join(lines) + "\nFAIL: std/regex missing passed/tests fields")
        ratio = f"{passed}/{len(tests)}"
        has_redos = any(
            isinstance(t, dict) and t.get("name") == "ReDoS: (a?){n}a{n} is linear" and t.get("ok") is True
            for t in tests
        )
        if ratio != "15/15" or not has_redos:
            raise RuntimeError("\n".join(lines) + f"\nFAIL: std/regex expected 15/15 incl. ReDoS guards, got {ratio}")
        lines.append(f"std/regex: {ratio} passed (ReDoS guards included)")
    return lines

def check_init_demo():
    # `pionc init` scaffolds a package that is check/test/run/fmt-clean as is.
    demo = os.path.join(g_tmp, "demo")
    lines = []
    rc, out, err = run_cmd([pionc2, "init", "--json", demo])
    if out:
        lines.append(out.rstrip())
    if err:
        lines.append(err.rstrip())
    if rc != 0:
        raise RuntimeError("\n".join(lines) + f"\nFAIL: pionc2 init --json failed (rc={rc})")
    rc, out, err = run_cmd([pionc2, "check", "--json", demo])
    if err:
        lines.append(err.rstrip())
    if rc != 0 or parse_json_obj(out, "init check").get("ok") is not True:
        raise RuntimeError("\n".join(lines) + f"\nFAIL: pionc2 check --json <init demo> failed (rc={rc}): {out}")
    rc, out, err = run_cmd([pionc2, "test", "--json", demo])
    lines.append(f"pionc2 test --json <init demo> -> {out.rstrip()}")
    if err:
        lines.append(err.rstrip())
    if rc != 0:
        raise RuntimeError("\n".join(lines) + f"\nFAIL: pionc2 test --json <init demo> failed (rc={rc})")
    data = parse_json_obj(out, "init test")
    if data.get("ok") is not True or data.get("failed") != 0:
        raise RuntimeError("\n".join(lines) + f"\nFAIL: pionc2 test --json <init demo> failed (rc={rc})")
    rc, out, err = run_cmd([pionc2, "run", demo])
    if out:
        lines.append(out.rstrip())
    if err:
        lines.append(err.rstrip())
    if rc != 0:
        raise RuntimeError("\n".join(lines) + f"\nFAIL: pionc2 run <init demo> failed (rc={rc})")
    rc, out, err = run_cmd([pionc2, "fmt", "--check", "--json", demo])
    if err:
        lines.append(err.rstrip())
    if rc != 0 or parse_json_obj(out, "init fmt").get("ok") is not True:
        raise RuntimeError("\n".join(lines) + f"\nFAIL: pionc2 fmt --check --json <init demo> failed (rc={rc}): {out}")
    return lines

def check_ioerr_spec():
    # std/ioerr: every error code pion_ioerr.h maps is documented in SPEC.md.
    rc, out, err = run_cmd(["sh", f"{root_dir}/scripts/check-ioerr-spec.sh"])
    lines = []
    if out:
        lines.append(out.rstrip())
    if err:
        lines.append(err.rstrip())
    if rc != 0:
        raise RuntimeError("\n".join(lines) + f"\nFAIL: check-ioerr-spec.sh failed (rc={rc})")
    return lines

def check_docs():
    lines = []
    for dpkg in std_doc:
        rc, out, err = run_cmd([pionc2, "doc", "--json", f"{root_dir}/{dpkg}"])
        if err:
            lines.append(err.rstrip())
        if rc != 0:
            raise RuntimeError("\n".join(lines) + f"\nFAIL: pionc2 doc --json {dpkg} failed (rc={rc})")
        d = parse_json_obj(out, f"pionc2 doc --json {dpkg}")
        pkgs = d.get("packages")
        if not isinstance(pkgs, list):
            raise RuntimeError("\n".join(lines) + f"\nFAIL: pionc2 doc --json {dpkg} missing packages list")
        lines.append(
            "pionc2 doc --json %s -> valid JSON, %d package(s), %d public item(s)"
            % (dpkg, len(pkgs), sum(len(p["items"]) for p in pkgs))
        )
    return lines

# Schedule longest / I/O-wait-heavy packages first so they overlap with CPU work
# and warm shared std/* deps in CAS before std/fetch and std/cmdtest run.
first = ["std/proc", "std/dial", "std/fs", "std/tls", "std/os", "examples/text_stats", "std/json", "std/http", "std/regex", "std/ioerr", "std/net"]
late = ["std/fetch", "std/cmdtest"]
unit_all = ["examples/text_stats"] + std_unit
unit_set = set(unit_all)
ordered = [p for p in first if p in unit_set]
seen = set(ordered) | set(late)
ordered.extend(p for p in unit_all if p not in seen)
ordered.extend(p for p in late if p in unit_set)

jobs = min(3, os.cpu_count() or 1)
if jobs < 1:
    jobs = 1

tasks = [(f"test:{p}", lambda pkg=p: check_test_pkg(pkg)) for p in ordered]
tasks.insert(min(7, len(tasks)), ("init", check_init_demo))
tasks.insert(min(8, len(tasks)), ("ioerr_spec", check_ioerr_spec))
tasks.insert(min(9, len(tasks)), ("docs", check_docs))

errors = []
results = [None] * len(tasks)
with ThreadPoolExecutor(max_workers=jobs) as pool:
    futs = [pool.submit(fn) for _, fn in tasks]
    for i, fut in enumerate(futs):
        try:
            results[i] = fut.result()
        except Exception as exc:
            errors.append((tasks[i][0], str(exc)))

for lines in results:
    if lines:
        print("\n".join(lines))
if errors:
    for name, msg in errors:
        print(msg, file=sys.stderr)
    sys.exit(1)
print(f"[SUMMARY] std_tests: {len(test_totals)} packages, {sum(test_totals.values())} tests")
PYEOF
      echo "[SUMMARY] std_tests (std/*, text_stats, regex 15/15 ReDoS, init, doc): OK"
      ;;
    strict_stub)
      STRICT_OUT="$(PION_STRICT_STUB=1 "$PIONC2" check --json "$ROOT_DIR/examples/pion_station" "$ROOT_DIR/examples/http_kv_service" "$ROOT_DIR/examples/http_event_server" "$ROOT_DIR/examples/http_loopback")"
      if ! printf '%s' "$STRICT_OUT" | grep -q '"ok":true'; then
        echo "FAIL: PION_STRICT_STUB=1 multi-pkg check failed: $STRICT_OUT" >&2
        exit 1
      fi
      for J in 1 2; do
        FAIL_CAS="$(mktemp -d "${TMPDIR:-/tmp}/pion_strict_stub_fail.XXXXXX")"
        FAIL_RC=0
        FAIL_OUT="$(PION_CACHE_DIR="$FAIL_CAS" PION_STRICT_STUB=1 PION_TEST_FORCE_STUB_FAIL=router "$PIONC2" check --jobs "$J" --json "$ROOT_DIR/examples/pion_station" "$ROOT_DIR/examples/http_kv_service")" || FAIL_RC=$?
        rm -rf "$FAIL_CAS"
        if [ "$FAIL_RC" -eq 0 ] || ! printf '%s' "$FAIL_OUT" | grep -q '"ok":false' || ! printf '%s' "$FAIL_OUT" | grep -q '"code":"E_INTERNAL_STUB"'; then
          echo "FAIL: PION_STRICT_STUB=1 failure injection (--jobs $J) expected E_INTERNAL_STUB (rc=$FAIL_RC): $FAIL_OUT" >&2
          exit 1
        fi
      done
      echo "[SUMMARY] strict_stub (PION_STRICT_STUB=1 multi-package check + --jobs 1/2 E_INTERNAL_STUB injection): OK"
      ;;
    dogfood_apps)
      for TPKG in examples/http_kv_service examples/http_event_server examples/sqlite_indexer; do
        TEST_OUT=$("$PIONC2" test --json "$ROOT_DIR/$TPKG")
        printf 'pionc2 test --json %s -> %s\n' "$TPKG" "$TEST_OUT"
        if ! printf '%s' "$TEST_OUT" | grep -q '"ok":true' || ! printf '%s' "$TEST_OUT" | grep -q '"failed":0'; then
          echo "FAIL: pionc2 test --json $TPKG failed" >&2
          exit 1
        fi
      done
      "$PIONC2" build --release -o "$G_TMP/http_kv_service" "$ROOT_DIR/examples/http_kv_service"
      "$G_TMP/http_kv_service" --self-test
      "$PIONC2" build --release -o "$G_TMP/http_event_server" "$ROOT_DIR/examples/http_event_server"
      "$G_TMP/http_event_server" --self-test
      "$PIONC2" build --release -o "$G_TMP/sqlite_indexer" "$ROOT_DIR/examples/sqlite_indexer"
      IDX_DB="$G_TMP/sqlite_indexer_check.db"
      IDX_JSON=$("$G_TMP/sqlite_indexer" "$ROOT_DIR/compiler/src/core" "$IDX_DB")
      echo "sqlite_indexer -> $(printf '%s' "$IDX_JSON" | cut -c1-160)..."
      IDX_WANT=$(printf '%s' "$IDX_JSON" | python3 -S -c 'import json, sys; t = json.load(sys.stdin)["totals"]; print("%d|%d" % (t["files"], t["lines"]))')
      if command -v sqlite3 >/dev/null 2>&1; then
        IDX_GOT=$(sqlite3 "$IDX_DB" "SELECT COUNT(*), SUM(lines) FROM files;")
        if [ "$IDX_GOT" != "$IDX_WANT" ]; then
          echo "FAIL: sqlite3 CLI sees $IDX_GOT, indexer reported $IDX_WANT" >&2
          exit 1
        fi
        echo "sqlite3 CLI cross-check: $IDX_GOT (files|lines) == indexer JSON"
      fi
      # std/http + std/json example over local path dependencies must build and link.
      "$PIONC2" build -o "$G_TMP/http_loopback" "$ROOT_DIR/examples/http_loopback"
      echo "[SUMMARY] dogfood_apps (http_kv_service, http_event_server, sqlite_indexer, http_loopback): OK"
      ;;
    standalone_e2e)
      "$PIONC2" run "$ROOT_DIR/examples/text_stats"
      "$PIONC2" run "$ROOT_DIR/tests/e2e/net_ffi.pion"
      "$PIONC2" run "$ROOT_DIR/tests/e2e/utf8_text.pion"
      P22A_OUT=$("$PIONC2" run "$ROOT_DIR/tests/e2e/p22a_systems_io.pion")
      echo "p22a_systems_io -> $P22A_OUT"
      [ "$P22A_OUT" = "p22a_systems_io ok" ] || { echo "FAIL: p22a_systems_io output mismatch" >&2; exit 1; }
      FSTRI_OUT=$(PION_FS_TRISTATE_DIR="$G_TMP" "$PIONC2" run "$ROOT_DIR/tests/e2e/fs_tristate_io.pion")
      [ "$FSTRI_OUT" = "fs_tristate_io ok" ] || { echo "FAIL: fs_tristate_io native mismatch: $FSTRI_OUT" >&2; exit 1; }
      PROC_U8_OUT=$(PION_PROC_UTF8_DIR="$G_TMP" "$PIONC2" run "$ROOT_DIR/tests/e2e/proc_utf8_io.pion")
      echo "proc_utf8_io -> $PROC_U8_OUT"
      [ "$PROC_U8_OUT" = "proc_utf8_io ok" ] || { echo "FAIL: proc_utf8_io native mismatch: $PROC_U8_OUT" >&2; exit 1; }
      if command -v node >/dev/null 2>&1; then
        FSTRI_W_OUT=$(PION_FS_TRISTATE_DIR="$G_TMP" "$PIONC2" run --target wasm32 "$ROOT_DIR/tests/e2e/fs_tristate_io.pion")
        [ "$FSTRI_W_OUT" = "fs_tristate_io ok" ] || { echo "FAIL: fs_tristate_io wasm32 mismatch: $FSTRI_W_OUT" >&2; exit 1; }
      fi
      P25A_OUT=$("$PIONC2" run "$ROOT_DIR/tests/e2e/p25a_c_varargs.pion")
      echo "p25a_c_varargs -> $P25A_OUT"
      [ "$P25A_OUT" = "a=42 b=-7 c=3.25" ] || { echo "FAIL: p25a_c_varargs output mismatch" >&2; exit 1; }
      P27A_OUT=$("$PIONC2" run "$ROOT_DIR/tests/e2e/p27a_ergonomics_bug4.pion")
      echo "p27a_ergonomics_bug4 -> $P27A_OUT"
      [ "$P27A_OUT" = "p27a_ergonomics_bug4 ok" ] || { echo "FAIL: p27a_ergonomics_bug4 output mismatch" >&2; exit 1; }
      P17A_OUT=$("$PIONC2" run "$ROOT_DIR/tests/e2e/p17a_ergonomics_mt.pion")
      echo "p17a_ergonomics_mt -> $P17A_OUT"
      [ "$P17A_OUT" = "p17a_ok log=2401 recs=3200 index=3200 keys=16" ] || { echo "FAIL: p17a_ergonomics_mt output mismatch" >&2; exit 1; }
      # Native libraries: `[link]` in pion.toml, `-l<lib>` on the CLI, and a failing link without them.
      "$PIONC2" run "$ROOT_DIR/tests/e2e/link_z"
      "$PIONC2" build -lz -o "$G_TMP/link_z_cli" "$ROOT_DIR/tests/e2e/link_z/src/main.pion"
      "$G_TMP/link_z_cli"
      if "$PIONC2" build -o "$G_TMP/link_z_nolib" "$ROOT_DIR/tests/e2e/link_z/src/main.pion" 2>/dev/null; then
        echo "FAIL: linking zlibVersion without -lz unexpectedly succeeded" >&2
        exit 1
      fi
      CROSS_O="$G_TMP/cross_ffi_traits.o"
      "$PIONC2" build --target amd64_sysv --emit-obj "$CROSS_O" "$ROOT_DIR/tests/e2e/ffi_traits.pion"
      CROSS_FILE=$(file "$CROSS_O")
      echo "$CROSS_FILE"
      printf '%s' "$CROSS_FILE" | grep -q 'ELF 64-bit LSB relocatable, x86-64' || {
        echo "FAIL: --target amd64_sysv --emit-obj did not produce an x86-64 ELF64 relocatable" >&2
        exit 1
      }
      # dyn Trait: fat-pointer dispatch, vtables, Option[dyn Trait] niche, freeze/drop.
      "$PIONC2" build -o "$G_TMP/dyn_trait" "$ROOT_DIR/tests/e2e/dyn_trait.pion"
      DYN_OUT=$("$G_TMP/dyn_trait")
      echo "dyn_trait -> $DYN_OUT"
      [ "$DYN_OUT" = "dyn_trait ok" ] || { echo "FAIL: dyn_trait output mismatch" >&2; exit 1; }
      # Wave J2: hot-path RC elision soundness (dev & --release + Wasm32 parity on single-threaded subset).
      "$PIONC2" build -o "$G_TMP/wave_j2_dev" "$ROOT_DIR/tests/e2e/wave_j2_rc_elision.pion"
      J2_DEV_OUT=$("$G_TMP/wave_j2_dev")
      "$PIONC2" build --release -o "$G_TMP/wave_j2_rel" "$ROOT_DIR/tests/e2e/wave_j2_rc_elision.pion"
      J2_REL_OUT=$("$G_TMP/wave_j2_rel")
      echo "wave_j2_rc_elision -> dev=$J2_DEV_OUT release=$J2_REL_OUT"
      case "$J2_DEV_OUT" in
        wave_j2_ok:*) ;;
        *) echo "FAIL: wave_j2_rc_elision bad dev output ($J2_DEV_OUT)" >&2; exit 1 ;;
      esac
      [ "$J2_DEV_OUT" = "$J2_REL_OUT" ] || {
        echo "FAIL: wave_j2_rc_elision dev/release mismatch (dev=$J2_DEV_OUT release=$J2_REL_OUT)" >&2
        exit 1
      }
      "$PIONC2" build --release -o "$G_TMP/wave_j2_st_rel" "$ROOT_DIR/tests/e2e/wave_j2_rc_elision_st.pion"
      J2_ST_NAT=$("$G_TMP/wave_j2_st_rel")
      case "$J2_ST_NAT" in
        wave_j2_st_ok:*) ;;
        *) echo "FAIL: wave_j2_rc_elision_st bad native output ($J2_ST_NAT)" >&2; exit 1 ;;
      esac
      if command -v node >/dev/null 2>&1; then
        "$PIONC2" build --release --target wasm32 -o "$G_TMP/wave_j2_st.wasm" "$ROOT_DIR/tests/e2e/wave_j2_rc_elision_st.pion"
        J2_ST_WASM=$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$G_TMP/wave_j2_st.wasm")
        echo "wave_j2_rc_elision_st -> native=$J2_ST_NAT wasm32=$J2_ST_WASM"
        [ "$J2_ST_NAT" = "$J2_ST_WASM" ] || {
          echo "FAIL: wave_j2_rc_elision_st native/wasm32 mismatch (native=$J2_ST_NAT wasm32=$J2_ST_WASM)" >&2
          exit 1
        }
      fi
      P2_DEV_OUT=$("$PIONC2" run "$ROOT_DIR/tests/e2e/p_clbg_p2_divrem_licm_strbuf.pion")
      "$PIONC2" build --release -o "$G_TMP/p_clbg_p2_rel" "$ROOT_DIR/tests/e2e/p_clbg_p2_divrem_licm_strbuf.pion"
      P2_REL_OUT=$("$G_TMP/p_clbg_p2_rel")
      echo "p_clbg_p2_divrem_licm_strbuf -> dev=$P2_DEV_OUT release=$P2_REL_OUT"
      [ "$P2_DEV_OUT" = "p_clbg_p2_divrem_licm_strbuf ok" ] || { echo "FAIL: p_clbg_p2 dev output ($P2_DEV_OUT)" >&2; exit 1; }
      [ "$P2_REL_OUT" = "p_clbg_p2_divrem_licm_strbuf ok" ] || { echo "FAIL: p_clbg_p2 rel output ($P2_REL_OUT)" >&2; exit 1; }
      if command -v node >/dev/null 2>&1; then
        "$PIONC2" build --release --target wasm32 -o "$G_TMP/p_clbg_p2.wasm" "$ROOT_DIR/tests/e2e/p_clbg_p2_divrem_licm_strbuf.pion"
        P2_WASM_OUT=$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$G_TMP/p_clbg_p2.wasm")
        echo "p_clbg_p2_divrem_licm_strbuf -> wasm32=$P2_WASM_OUT"
        [ "$P2_WASM_OUT" = "p_clbg_p2_divrem_licm_strbuf ok" ] || { echo "FAIL: p_clbg_p2 wasm32 output ($P2_WASM_OUT)" >&2; exit 1; }
      fi
      # CLBG P1: 2-variant null-niche enum 4-mode E2E (Native dev/release + Wasm32 dev/release)
      "$PIONC2" build -o "$G_TMP/p1_niche_dev" "$ROOT_DIR/tests/e2e/p_clbg_p1_null_niche_enum.pion"
      P1_DEV_OUT=$("$G_TMP/p1_niche_dev")
      "$PIONC2" build --release -o "$G_TMP/p1_niche_rel" "$ROOT_DIR/tests/e2e/p_clbg_p1_null_niche_enum.pion"
      P1_REL_OUT=$("$G_TMP/p1_niche_rel")
      echo "p_clbg_p1_null_niche_enum -> dev=$P1_DEV_OUT release=$P1_REL_OUT"
      [ "$P1_DEV_OUT" = "p1_ok s1=10 s2=64 s3=8 s4=60 s5=7 s6=28 s7=77 s8=39 s9=4102 s10=5 s11=441 s12=13" ] || {
        echo "FAIL: p_clbg_p1_null_niche_enum unexpected dev output ($P1_DEV_OUT)" >&2
        exit 1
      }
      [ "$P1_DEV_OUT" = "$P1_REL_OUT" ] || {
        echo "FAIL: p_clbg_p1_null_niche_enum dev/release mismatch" >&2
        exit 1
      }
      if command -v node >/dev/null 2>&1; then
        "$PIONC2" build --target wasm32 -o "$G_TMP/p1_niche_dev.wasm" "$ROOT_DIR/tests/e2e/p_clbg_p1_null_niche_enum.pion"
        P1_WASM_DEV=$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$G_TMP/p1_niche_dev.wasm")
        "$PIONC2" build --release --target wasm32 -o "$G_TMP/p1_niche_rel.wasm" "$ROOT_DIR/tests/e2e/p_clbg_p1_null_niche_enum.pion"
        P1_WASM_REL=$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$G_TMP/p1_niche_rel.wasm")
        echo "p_clbg_p1_null_niche_enum wasm32 -> dev=$P1_WASM_DEV release=$P1_WASM_REL"
        [ "$P1_DEV_OUT" = "$P1_WASM_DEV" ] && [ "$P1_DEV_OUT" = "$P1_WASM_REL" ] || {
          echo "FAIL: p_clbg_p1_null_niche_enum native/wasm32 mismatch" >&2
          exit 1
        }
      fi
      echo "[SUMMARY] standalone_e2e (text_stats, net_ffi, utf8, p22a/p25a/p27a/p17a, link_z, cross_elf, dyn_trait, wave_j2, p_clbg_p2, p1_niche): OK"
      ;;
    flagship_https_station)
      HTTPS_OUT=$("$PIONC2" test --json "$ROOT_DIR/examples/https_server")
      printf 'pionc2 test --json examples/https_server -> %s\n' "$HTTPS_OUT"
      if ! printf '%s' "$HTTPS_OUT" | grep -q '"ok":true' || ! printf '%s' "$HTTPS_OUT" | grep -q '"failed":0'; then
        echo "FAIL: pionc2 test --json examples/https_server failed" >&2
        exit 1
      fi
      # Flagship: HTTPS + SSE + SQLite WAL + dyn Handler + std/regex + worker pool.
      STATION_OUT=$(PION_VERIFY_MONO_CANON=1 "$PIONC2" test --deps --json "$ROOT_DIR/examples/pion_station")
      printf 'pionc2 test --json examples/pion_station -> %s\n' "$STATION_OUT"
      if ! printf '%s' "$STATION_OUT" | grep -q '"ok":true' || ! printf '%s' "$STATION_OUT" | grep -q '"failed":0'; then
        echo "FAIL: pionc2 test --json examples/pion_station failed" >&2
        exit 1
      fi
      echo "[SUMMARY] flagship_https_station (https_server + pion_station): OK"
      ;;
    *)
      echo "FAIL: unknown verify-all group: $GROUP" >&2
      exit 2
      ;;
  esac
  exit 0
fi

. "$ROOT_DIR/scripts/bg-lib.sh"
T_GATE_START=$(python3 -S -c 'import time; print(int(time.time()))')
MODE="full"
E2E_SHARD=""
while [ $# -gt 0 ]; do
  case "$1" in
    --bootstrap-only) MODE="bootstrap"; shift ;;
    --e2e-only) MODE="e2e"; shift ;;
    --e2e-offloaded) MODE="e2e-offloaded"; shift ;;
    --shard) E2E_SHARD="$2"; shift 2 ;;
    --shard=*) E2E_SHARD="${1#--shard=}"; shift ;;
    *) echo "usage: verify-all.sh [--bootstrap-only | --e2e-only [--shard i/N] | --e2e-offloaded]" >&2; exit 2 ;;
  esac
done
RT_LOG_DIR=$(mktemp -d)
HELLO_TMP=""
BG_WORKER_PIDS=""
BG_WORKER_N=0
S3_FMT_PID=""
S3_REPRO_PID=""
S3_PROV_PID=""
S3_SIZES_PID=""
cleanup_verify() {
  bg_kill $BG_WORKER_PIDS "$S3_FMT_PID" "$S3_REPRO_PID" "$S3_PROV_PID" "$S3_SIZES_PID"
  rm -rf "$RT_LOG_DIR"
  [ -z "$HELLO_TMP" ] || rm -rf "$HELLO_TMP"
}
trap cleanup_verify EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$MODE" != "e2e" ] && [ "$MODE" != "e2e-offloaded" ]; then
echo "=== [1/6] Runtime Gate (libpionrt.a + QBE; functional checks + TSan + ASan + smoke + profiler overlapped with bootstrap) ==="
sh "$ROOT_DIR/scripts/test-runtime.sh" --prep-only
# Coordinate background runtime gates through a bounded LPT mkdir-claim pool
# so bootstrap.sh's single-threaded critical path (Stage 0..3) keeps 1 full
# core uncontested while remaining cores drain the longest tasks first.
BG_NCORES=$(sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || echo 3)
case "$BG_NCORES" in
  ""|*[!0-9]*) BG_NCORES=3 ;;
esac
[ "$BG_NCORES" -ge 1 ] 2>/dev/null || BG_NCORES=3
BG_LANES=$((BG_NCORES - 1))
[ "$BG_LANES" -ge 1 ] || BG_LANES=1
[ "$BG_LANES" -le 6 ] || BG_LANES=6
BG_RT_JOBS=$(((BG_NCORES - 1) / BG_LANES))
[ "$BG_RT_JOBS" -ge 1 ] || BG_RT_JOBS=1
case "${PION_RT_JOBS:-}" in
  ""|*[!0-9]*) ;;
  *)
    _va_rj="$PION_RT_JOBS"
    while [ "${_va_rj#0}" != "$_va_rj" ]; do _va_rj="${_va_rj#0}"; done
    if [ -n "$_va_rj" ] && [ "${#_va_rj}" -le 6 ] && [ "$_va_rj" -lt "$BG_RT_JOBS" ]; then
      BG_RT_JOBS="$_va_rj"
    fi
    ;;
esac

# Build std C objects once beside libpionrt.a (as a released toolchain carries them)
# so E2E suites reuse them instead of recompiling them in every fresh cache.
# scripts/ci-toolchain.py also reuses them via PION_STD_C_OBJS during staging.
rm -rf "$OUT_DIR/std-c-obj"

RT_QUEUE_DIR="$RT_LOG_DIR/queue"
mkdir -p "$RT_QUEUE_DIR"
# LPT descending order; when qbe-san is cold, promote prof right after tsan
# because prof chains san-rt-env.sh in --bootstrap-only mode.
if [ ! -x "$OUT_DIR/qbe-san/qbe" ]; then
  RT_TASK_LIST="tsan prof post asan std_c smoke"
else
  RT_TASK_LIST="tsan post asan prof std_c smoke"
fi
RT_TASK_N=0
for _rt_t in $RT_TASK_LIST; do
  RT_TASK_N=$((RT_TASK_N + 1))
  printf '%s\n' "$_rt_t" > "$RT_QUEUE_DIR/$RT_TASK_N.task"
done

_va_spawn_worker() {
  BG_WORKER_N=$((BG_WORKER_N + 1))
  bg_start "$RT_LOG_DIR/worker_${BG_WORKER_N}.log" nice -n 10 env \
    ROOT_DIR="$ROOT_DIR" OUT_DIR="$OUT_DIR" RT_LOG_DIR="$RT_LOG_DIR" \
    RT_QUEUE_DIR="$RT_QUEUE_DIR" RT_TASK_N="$RT_TASK_N" \
    VA_MODE="$MODE" PION_RT_JOBS="$BG_RT_JOBS" \
    sh -eu -c '
      run_rt_task() {
        case "$1" in
          post)
            sh "$ROOT_DIR/scripts/test-runtime.sh" --step post
            ;;
          tsan)
            sh "$ROOT_DIR/scripts/test-runtime.sh" --step tsan
            ;;
          asan)
            sh "$ROOT_DIR/scripts/test-runtime.sh" --step asan
            ;;
          smoke)
            sh "$ROOT_DIR/scripts/test-runtime.sh" --step smoke
            ;;
          prof)
            # Bootstrap needs only the normal runtime. Chain sanitizer prebuilds after
            # the profiler build to bound compiler concurrency. Full mode sources the
            # same script in the parent later to export its environment for E2E.
            PROF_CC="${CC:-cc}"
            PROF_FP_FLAGS="-fno-omit-frame-pointer"
            if "$PROF_CC" -mno-omit-leaf-frame-pointer -x c -c /dev/null -o /dev/null 2>/dev/null; then
              PROF_FP_FLAGS="$PROF_FP_FLAGS -mno-omit-leaf-frame-pointer"
            fi
            CC="$PROF_CC" sh "$ROOT_DIR/scripts/build-prof-rt.sh" --out-dir "$OUT_DIR"
            . "$ROOT_DIR/scripts/need-built.sh"
            need_built build-prof-rt.sh "$OUT_DIR/libpionrt_prof.a"
            "$PROF_CC" -std=c11 -O2 -DPION_PROF=1 $PROF_FP_FLAGS -Wall -Wextra -Werror -I"$ROOT_DIR/runtime" \
              "$ROOT_DIR/runtime/test_prof.c" "$OUT_DIR/libpionrt_prof.a" -lm -lpthread -o "$OUT_DIR/test_prof"
            # Static disassembly check does not need idle CPU; run while bootstrap proceeds.
            sh "$ROOT_DIR/runtime/test_prof_signal.sh" "$OUT_DIR/libpionrt_prof.a"
            if [ "$VA_MODE" = "bootstrap" ]; then
              . "$ROOT_DIR/scripts/san-rt-env.sh"
            fi
            ;;
          std_c)
            CC="${CC:-clang}" MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-12.0}" \
              sh "$ROOT_DIR/scripts/build-std-c-objs.sh" --out-dir "$RT_LOG_DIR/std_c"
            { "${CC:-clang}" --version; as --version 2>/dev/null || true; } > "$RT_LOG_DIR/std_c/lib/std-c-obj/built-with"
            ;;
          *)
            echo "FAIL: unknown runtime pool task: $1" >&2
            return 2
            ;;
        esac
      }
      _jp=""
      trap '\''trap "" INT TERM HUP; [ -z "$_jp" ] || { kill "$_jp" 2>/dev/null || true; wait "$_jp" 2>/dev/null || true; }'\'' EXIT
      trap "exit 130" INT
      trap "exit 143" TERM
      trap "exit 129" HUP
      _k=0
      while [ "$_k" -lt "$RT_TASK_N" ]; do
        _k=$((_k + 1))
        mkdir "$RT_QUEUE_DIR/$_k.claim" 2>/dev/null || continue
        read -r _task < "$RT_QUEUE_DIR/$_k.task"
        (set -e; run_rt_task "$_task") > "$RT_LOG_DIR/$_task.log" 2>&1 &
        _jp=$!
        _rc=0
        wait "$_jp" || _rc=$?
        _jp=""
        printf "%s\n" "$_rc" > "$RT_LOG_DIR/$_task.rc"
      done
    '
  BG_WORKER_PIDS="${BG_WORKER_PIDS:+$BG_WORKER_PIDS }$BG_PID"
}

echo "Runtime pool: bg_lanes=$BG_LANES, PION_RT_JOBS=$BG_RT_JOBS, ncpu=$BG_NCORES, order=[$RT_TASK_LIST]"
_va_l=0
while [ "$_va_l" -lt "$BG_LANES" ]; do
  _va_l=$((_va_l + 1))
  _va_spawn_worker
done

echo "=== [2/6] 9/9 Pure-Pion Fixed-Point Self-Hosting Bootstrap (seed -> pionc0 -> pionc1 -> pionc2, core tests and multicore bench deferred) ==="
PION_BENCH_ONLY=0 PION_STAGE0_ONLY=0 PION_SKIP_RT_TEST=1 PION_SKIP_QBE_BUILD=1 PION_DEFER_CORE_TEST=1 PION_SKIP_BENCH=1 \
  sh "$ROOT_DIR/scripts/bootstrap.sh"

# Reclaim the core freed by bootstrap.sh when queued tasks remain unclaimed.
if [ "$BG_NCORES" -ge 2 ]; then
  _va_qk=0
  while [ "$_va_qk" -lt "$RT_TASK_N" ]; do
    _va_qk=$((_va_qk + 1))
    if [ ! -d "$RT_QUEUE_DIR/$_va_qk.claim" ]; then
      _va_spawn_worker
      break
    fi
  done
fi

PIONC2="$OUT_DIR/pionc2"
export PION_QBE="$OUT_DIR/qbe"
export PION_RT_LIB="$OUT_DIR/libpionrt.a"

echo "=== [3/6] Standalone pionc2 Formatter Check & Size Ratchets ==="
S3_LOG_DIR="$RT_LOG_DIR/s3"
HELLO_TMP=$(mktemp -d)
mkdir -p "$S3_LOG_DIR"
# fmt --check, UTF-8 fmt idempotency, test-repro.py, test-provenance.py, and
# the native + Wasm32 size ratchets are orthogonal; run them concurrently.
bg_start "$S3_LOG_DIR/fmt.log" sh -euc '
  ROOT_DIR=$1
  PIONC2=$2
  # `fmt --check` on a directory covers every package below it: "$ROOT_DIR/std"
  # is every std package with its e2e apps.
  FMT_OUT=$("$PIONC2" fmt --check --json "$ROOT_DIR/examples/text_stats" "$ROOT_DIR/benchmarks/pion" \
    "$ROOT_DIR/examples/http_loopback" \
    "$ROOT_DIR/tests/e2e/net_ffi.pion" "$ROOT_DIR/tests/e2e/link_z" "$ROOT_DIR/examples/http_kv_service" \
    "$ROOT_DIR/examples/http_event_server" "$ROOT_DIR/examples/sqlite_indexer" \
    "$ROOT_DIR/tests/e2e/utf8_text.pion" "$ROOT_DIR/std" \
    "$ROOT_DIR/tests/e2e/p17a_ergonomics_mt.pion" "$ROOT_DIR/examples/https_server" \
    "$ROOT_DIR/tests/e2e/dyn_trait.pion" "$ROOT_DIR/tests/e2e/p22a_systems_io.pion" \
    "$ROOT_DIR/tests/e2e/p25a_c_varargs.pion" "$ROOT_DIR/tests/e2e/proc_utf8_io.pion" "$ROOT_DIR/tests/e2e/p27a_ergonomics_bug4.pion" \
    "$ROOT_DIR/examples/pion_station")
  printf "pionc2 fmt --check --json -> %s\n" "$FMT_OUT"
  if ! printf "%s" "$FMT_OUT" | grep -q "\"ok\":true"; then
    echo "FAIL: pionc2 fmt --check --json reported unformatted files" >&2
    exit 1
  fi
  # Non-ASCII UTF-8 (strings, comments) survives formatting byte-for-byte and stays idempotent.
  UTF8_TMP=$(mktemp -d)
  trap "rm -rf \"\$UTF8_TMP\"" EXIT
  printf "// \344\270\255\346\226\207  \346\263\250\351\207\212\nfn f() -> String {\n      let   s = \"\344\275\240\345\245\275\"  +  \"\360\237\232\200\"   // \342\234\223\n  s\n}\n" > "$UTF8_TMP/u.pion"
  printf "// \344\270\255\346\226\207  \346\263\250\351\207\212\nfn f() -> String {\n  let s = \"\344\275\240\345\245\275\" + \"\360\237\232\200\" // \342\234\223\n  s\n}\n" > "$UTF8_TMP/want.pion"
  "$PIONC2" fmt "$UTF8_TMP/u.pion"
  if ! cmp "$UTF8_TMP/u.pion" "$UTF8_TMP/want.pion"; then
    echo "FAIL: pionc2 fmt changed non-ASCII UTF-8 text" >&2
    exit 1
  fi
  "$PIONC2" fmt --check --json "$UTF8_TMP/u.pion" | grep -q "\"ok\":true"
  echo "pionc2 fmt keeps UTF-8 text byte-for-byte: OK"
' s3_fmt "$ROOT_DIR" "$PIONC2"
S3_FMT_PID="$BG_PID"
bg_start "$S3_LOG_DIR/repro.log" python3 -S "$ROOT_DIR/scripts/test-repro.py" "$PIONC2"
S3_REPRO_PID="$BG_PID"
bg_start "$S3_LOG_DIR/prov.log" python3 -S "$ROOT_DIR/scripts/test-provenance.py" "$PIONC2"
S3_PROV_PID="$BG_PID"
# Size ratchet (benchmarks/example-size.tsv): isolated CAS prevents lock contention
# and avoids polluting the host cache.
bg_start "$S3_LOG_DIR/sizes.log" sh -euc '
  ROOT_DIR=$1
  PIONC2=$2
  HELLO_TMP=$3
  export PION_CACHE_DIR="$HELLO_TMP/cas"
  mkdir -p "$PION_CACHE_DIR"
  "$PIONC2" build --release -o "$HELLO_TMP/hello" "$ROOT_DIR/benchmarks/pion/hello.pion"
  sh "$ROOT_DIR/scripts/check-example-size.sh" hello "$HELLO_TMP/hello"
  for _ws_spec in \
    "hello:benchmarks/pion/hello.pion" \
    "json_query:benchmarks/v2/pion/json_query.pion" \
    "bytecode_vm:benchmarks/v2/pion/bytecode_vm.pion" \
    "hashmap_str:benchmarks/pion/hashmap_str.pion"; do
    _ws_name="${_ws_spec%%:*}"
    _ws_src="${_ws_spec#*:}"
    "$PIONC2" build --release --no-provenance --target wasm32 --no-wasm-opt -o "$HELLO_TMP/${_ws_name}.wasm" "$ROOT_DIR/${_ws_src}"
    sh "$ROOT_DIR/scripts/check-example-size.sh" "$_ws_name" "$HELLO_TMP/${_ws_name}.wasm"
  done
' s3_sizes "$ROOT_DIR" "$PIONC2" "$HELLO_TMP"
S3_SIZES_PID="$BG_PID"

S3_FAIL=0
if ! bg_join "$S3_FMT_PID" "$S3_LOG_DIR/fmt.log"; then
  S3_FAIL=1
  echo "FAIL: pionc2 fmt check" >&2
fi
S3_FMT_PID=""
if ! bg_join "$S3_REPRO_PID" "$S3_LOG_DIR/repro.log"; then
  S3_FAIL=1
  echo "FAIL: test-repro.py" >&2
fi
S3_REPRO_PID=""
if ! bg_join "$S3_PROV_PID" "$S3_LOG_DIR/prov.log"; then
  S3_FAIL=1
  echo "FAIL: test-provenance.py" >&2
fi
S3_PROV_PID=""
if ! bg_join "$S3_SIZES_PID" "$S3_LOG_DIR/sizes.log"; then
  S3_FAIL=1
  echo "FAIL: example size ratchets" >&2
fi
S3_SIZES_PID=""
rm -rf "$HELLO_TMP"
HELLO_TMP=""
if [ "$S3_FAIL" -ne 0 ]; then
  exit 1
fi

echo "=== Joining async runtime gates (post + TSan + ASan + QBE smoke + profiler build) ==="
RT_FAIL=0
_va_wi=0
for _va_wp in $BG_WORKER_PIDS; do
  _va_wi=$((_va_wi + 1))
  if ! bg_join "$_va_wp" "$RT_LOG_DIR/worker_${_va_wi}.log"; then
    RT_FAIL=1
    echo "FAIL: runtime pool worker ${_va_wi}" >&2
  fi
done
BG_WORKER_PIDS=""
for _va_spec in \
  "post:runtime functional checks (post)" \
  "tsan:runtime ThreadSanitizer step" \
  "asan:runtime AddressSanitizer step" \
  "smoke:QBE smoke step" \
  "prof:profiler build or sanitizer prebuild" \
  "std_c:prebuilt std C objects build"; do
  _va_t="${_va_spec%%:*}"
  _va_label="${_va_spec#*:}"
  [ ! -f "$RT_LOG_DIR/$_va_t.log" ] || cat "$RT_LOG_DIR/$_va_t.log"
  _va_rc=$(cat "$RT_LOG_DIR/$_va_t.rc" 2>/dev/null || echo "missing")
  if [ "$_va_rc" != "0" ]; then
    RT_FAIL=1
    echo "FAIL: ${_va_label} (exit ${_va_rc})" >&2
  fi
done
if [ "$RT_FAIL" -eq 0 ]; then
  rm -rf "$OUT_DIR/std-c-obj"
  mv "$RT_LOG_DIR/std_c/lib/std-c-obj" "$OUT_DIR/std-c-obj"
fi
if [ "$RT_FAIL" -ne 0 ]; then
  exit 1
fi

if [ -s "$OUT_DIR/libpionrt_prof.a" ]; then
  export PION_RT_PROF_LIB="$OUT_DIR/libpionrt_prof.a"
fi
if [ -s "$OUT_DIR/libpionrt_cli_prof.a" ]; then
  export PION_RT_CLI_PROF_LIB="$OUT_DIR/libpionrt_cli_prof.a"
fi

# Run sampling and multicore measurements without background CPU load.
sh "$ROOT_DIR/scripts/test-runtime.sh" --step bench
"$OUT_DIR/test_prof"
if [ "${PION_SKIP_BENCH:-0}" != "1" ]; then
  PION_BENCH_ONLY=1 PION_SKIP_RT_TEST=1 PION_SKIP_QBE_BUILD=1 sh "$ROOT_DIR/scripts/bootstrap.sh"
fi

if [ "$MODE" = "bootstrap" ]; then
  # Warm immutable compiler/linker probes (ccver/) once with the pre-bootstrap
  # toolchain environment so out-macos.tar ships the exact keys --e2e-only reads.
  if [ "$(uname -s)" = "Darwin" ] && [ -z "${TOOLCHAINS:-}" ] && [ -x "$PIONC2" ]; then
    rm -rf "$OUT_DIR/ccver"
    _va_boot_ccver_dir="$(mktemp -d "${TMPDIR:-/tmp}/pion_boot_ccver.XXXXXX")"
    mkdir -p "$_va_boot_ccver_dir/pkg/src" "$_va_boot_ccver_dir/cas"
    printf '[package]\nname = "ccseed"\nversion = "0.1.0"\n[link]\nc_sources = ["s.c"]\n' > "$_va_boot_ccver_dir/pkg/pion.toml"
    printf 'int ccseed_val(void) { return 1; }\n' > "$_va_boot_ccver_dir/pkg/s.c"
    printf 'extern "C" fn ccseed_val() -> Int = "ccseed_val"\npub fn main() -> Int { unsafe { ccseed_val() } }\n' > "$_va_boot_ccver_dir/pkg/src/main.pion"
    if (
      export PATH="$_ORIG_PATH"
      if [ -z "$_ORIG_SDKROOT_SET" ]; then unset SDKROOT; else export SDKROOT="$_ORIG_SDKROOT"; fi
      if [ -z "$_ORIG_CPATH_SET" ]; then unset CPATH; else export CPATH="$_ORIG_CPATH"; fi
      if [ -z "$_ORIG_LIBPATH_SET" ]; then unset LIBRARY_PATH; else export LIBRARY_PATH="$_ORIG_LIBPATH"; fi
      PION_CACHE_DIR="$_va_boot_ccver_dir/cas" "$PIONC2" build -o "$_va_boot_ccver_dir/bin" "$_va_boot_ccver_dir/pkg" >/dev/null 2>&1
    ) && [ -d "$_va_boot_ccver_dir/cas/ccver" ]; then
      _va_cv_stage="$OUT_DIR/ccver.tmp.$$"
      rm -rf "$_va_cv_stage"
      mkdir -p "$_va_cv_stage"
      _va_cv_n=0
      for _va_cf in "$_va_boot_ccver_dir/cas/ccver"/*; do
        if [ -f "$_va_cf" ] && [ ! -L "$_va_cf" ]; then
          if cp -f "$_va_cf" "$_va_cv_stage/" 2>/dev/null; then
            _va_cv_n=$((_va_cv_n + 1))
          fi
        fi
      done
      if [ "$_va_cv_n" -gt 0 ]; then
        mv "$_va_cv_stage" "$OUT_DIR/ccver"
        echo "Warmed $OUT_DIR/ccver/ ($_va_cv_n file(s)) for macOS E2E shards"
      else
        rm -rf "$_va_cv_stage"
      fi
    fi
    rm -rf "$_va_boot_ccver_dir"
  fi
  echo "=== VERIFY-ALL BOOTSTRAP GATES PASSED ==="
  GATE_ELAPSED_S=$(( $(python3 -S -c 'import time; print(int(time.time()))') - T_GATE_START ))
  echo "verify-all.sh --bootstrap-only duration: ${GATE_ELAPSED_S}s"
  if [ "$GATE_ELAPSED_S" -gt 60 ]; then
    if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
      echo "::warning title=CI duration > 60s::verify-all.sh --bootstrap-only took ${GATE_ELAPSED_S}s (target <= 60s, hard timeout 180s)"
    fi
    echo "[WARN] verify-all.sh --bootstrap-only took ${GATE_ELAPSED_S}s (> 60s target)"
  fi
  exit 0
fi
else
  PIONC2="$OUT_DIR/pionc2"
  [ -x "$PIONC2" ] || { echo "FAIL: --e2e-only / --e2e-offloaded requires prebuilt $PIONC2" >&2; exit 1; }
  [ -x "$OUT_DIR/qbe" ] || { echo "FAIL: --e2e-only requires prebuilt $OUT_DIR/qbe" >&2; exit 1; }
  export PION_QBE="$OUT_DIR/qbe"
  export PION_RT_LIB="$OUT_DIR/libpionrt.a"
  if [ -s "$OUT_DIR/libpionrt_asan.a" ]; then
    export PION_ASAN_RT_LIB="$OUT_DIR/libpionrt_asan.a"
    export PION_RT_ASAN_LIB="$OUT_DIR/libpionrt_asan.a"
  fi
  if [ -s "$OUT_DIR/libpionrt_tsan.a" ]; then
    export PION_TSAN_RT_LIB="$OUT_DIR/libpionrt_tsan.a"
  fi
  if [ -s "$OUT_DIR/libpionrt_prof.a" ]; then
    export PION_RT_PROF_LIB="$OUT_DIR/libpionrt_prof.a"
  fi
  if [ -s "$OUT_DIR/libpionrt_cli_prof.a" ]; then
    export PION_RT_CLI_PROF_LIB="$OUT_DIR/libpionrt_cli_prof.a"
  fi
  if [ -x "$OUT_DIR/qbe-san/qbe" ]; then
    export PION_QBE_SAN_DIR="$OUT_DIR/qbe-san"
    export PION_QBE_SAN="$OUT_DIR/qbe-san/qbe"
  fi
fi

echo "=== [4-6/6] Parallel Test Runner, E2E Suites, Cross ELF64 .o & Flagship Dogfood ==="
# Restore pre-bootstrap PATH/SDKROOT before E2E so std_prebuilt.pion can reuse out/std-c-obj.
if [ "$MODE" = "full" ] && [ "$(uname -s)" = "Darwin" ]; then
  export PATH="$_ORIG_PATH"
  if [ -z "$_ORIG_SDKROOT_SET" ]; then unset SDKROOT; else export SDKROOT="$_ORIG_SDKROOT"; fi
fi
# Bypass macOS /usr/bin xcrun shims for non-SDK tools only (never cc/clang/ld, never export SDKROOT)
# so std_prebuilt.pion keeps hitting out/std-c-obj while avoiding ~17ms/call shim latency.
if [ "$(uname -s)" = "Darwin" ]; then
  _xc_bin="$RT_LOG_DIR/xcbin"
  mkdir -p "$_xc_bin"
  _xc_any=0
  for _xc_tool in git ar strip ranlib nm otool lipo; do
    _xc_p="$(xcrun --find "$_xc_tool" 2>/dev/null || true)"
    if [ -n "$_xc_p" ] && [ -x "$_xc_p" ]; then
      ln -sf "$_xc_p" "$_xc_bin/$_xc_tool"
      _xc_any=1
      if [ "$_xc_tool" = git ]; then
        _xc_root="$(dirname -- "$(dirname -- "$_xc_p")")"
        if [ -z "${GIT_TEMPLATE_DIR:-}" ] && [ -d "$_xc_root/share/git-core/templates" ]; then
          export GIT_TEMPLATE_DIR="$_xc_root/share/git-core/templates"
        fi
        if [ -z "${GIT_EXEC_PATH:-}" ] && [ -d "$_xc_root/libexec/git-core" ]; then
          export GIT_EXEC_PATH="$_xc_root/libexec/git-core"
        fi
      fi
    fi
  done
  if [ "$_xc_any" -eq 1 ]; then
    export PATH="$_xc_bin:$PATH"
  fi
fi
# Warm immutable compiler/linker probes (`ccver/`) once per shard so isolated
# E2E caches and core-test.sh skip redundant cold `cc --version`/libSystem probes.
_va_ccver_nonempty() {
  [ -n "${1:-}" ] && [ -d "$1" ] || return 1
  for _va_cf in "$1"/*; do
    [ -f "$_va_cf" ] && [ ! -L "$_va_cf" ] && return 0
  done
  return 1
}
if [ -z "${TOOLCHAINS:-}" ] && ! _va_ccver_nonempty "${PION_E2E_CCVER_SEED:-}"; then
  if [ -n "${PION_CACHE_DIR:-}" ] && _va_ccver_nonempty "$PION_CACHE_DIR/ccver"; then
    export PION_E2E_CCVER_SEED="$PION_CACHE_DIR/ccver"
  elif _va_ccver_nonempty "$OUT_DIR/ccver"; then
    export PION_E2E_CCVER_SEED="$OUT_DIR/ccver"
  elif [ -x "$PIONC2" ]; then
    _va_cs_dir="$RT_LOG_DIR/ccver_seed"
    mkdir -p "$_va_cs_dir/pkg/src" "$_va_cs_dir/cas"
    printf '[package]\nname = "ccseed"\nversion = "0.1.0"\n[link]\nc_sources = ["s.c"]\n' > "$_va_cs_dir/pkg/pion.toml"
    printf 'int ccseed_val(void) { return 1; }\n' > "$_va_cs_dir/pkg/s.c"
    printf 'extern "C" fn ccseed_val() -> Int = "ccseed_val"\npub fn main() -> Int { unsafe { ccseed_val() } }\n' > "$_va_cs_dir/pkg/src/main.pion"
    if PION_CACHE_DIR="$_va_cs_dir/cas" "$PIONC2" build -o "$_va_cs_dir/bin" "$_va_cs_dir/pkg" >/dev/null 2>&1 && _va_ccver_nonempty "$_va_cs_dir/cas/ccver"; then
      export PION_E2E_CCVER_SEED="$_va_cs_dir/cas/ccver"
    fi
    rm -rf "$_va_cs_dir/pkg" "$_va_cs_dir/bin"
  fi
fi
# Independent test groups, E2E suites, dogfood apps and flagship TLS/SQLite tests
# (each in its own mktemp -d + CAS, ephemeral ports, nothing written to the source
# tree or out/) run concurrently; see scripts/run-e2e-parallel.sh.
export ROOT_DIR OUT_DIR PIONC2
# Xcode's python3 comes first on PATH (above), and its LibreSSL has no TLS 1.3. The
# suites with a Python peer take $PYTHON.
if [ -z "${PYTHON:-}" ] && [ -x /opt/homebrew/bin/python3 ]; then
  export PYTHON=/opt/homebrew/bin/python3
fi
if [ "$MODE" = "full" ]; then
  # One ASan/TSan build of the runtime + ASan+UBSan QBE for all suites (see scripts/san-rt.sh).
  . "$ROOT_DIR/scripts/san-rt-env.sh"
fi
E2E_CMDS="$RT_LOG_DIR/e2e_cmds.txt"
: > "$E2E_CMDS"
cat >> "$E2E_CMDS" <<'E2E'
# Hoisted heaviest static suites ahead of generated std/*/e2e lines so each shard starts its longest task at t=0.
# Gate [2/6] step [6/9], deferred by PION_DEFER_CORE_TEST=1: the compiler's unit tests. Those of compiler/src/cli read and link Mach-O and fork workers.
PION_CACHE_DIR="$OUT_DIR/cas_core_test" sh "$ROOT_DIR/scripts/core-test.sh" "$PIONC2"; RC=$?; rm -rf "$OUT_DIR/cas_core_test"; exit $RC  # shard 1
sh "$ROOT_DIR/std/tls/e2e/run_e2e.sh" "$PIONC2"  # shard 2
# PR-3: multi-package workspace topological parallel build (hoisted to avoid 22s tail straggler).
sh "$ROOT_DIR/tests/e2e/ws_parallel_build/run_e2e.sh" "$PIONC2"  # shard 1
# P29-A/B: assembly for all 11 targets, host and Xcode links, Darwin AR and cross-runtime archives.
sh "$ROOT_DIR/tests/e2e/p29a_multi_target/run_e2e.sh" "$PIONC2"  # shard 0
PION_SHARD=1/4 sh "$ROOT_DIR/tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh" "$PIONC2"  # shard 2
# fsum/hstat/osha: package signature summary CAS (fsum:<key>, .sigh per unit), stat-fingerprint source hash cache and object hash sidecars (cold -> MISS -> HIT, body edit HIT, signature edit MISS, truncated / tampered summaries, same-size same-mtime rewrite, stale sidecars; every incremental binary == cold).
sh "$ROOT_DIR/tests/e2e/fsum_stat_cache/run_e2e.sh" "$PIONC2"  # shard 0
# E2E: testmeta CAS fast path, streaming test SSA, and invalidation soundness.
sh "$ROOT_DIR/tests/e2e/testmeta_cas/run_e2e.sh" "$PIONC2"  # shard 1
# Wave J4b: Cargo-style package aliases, canonical package IDs, lockfile compat & C-export collision guard.
sh "$ROOT_DIR/tests/e2e/wave_j4b_pkg_alias/run_e2e.sh" "$PIONC2"  # shard 1
E2E
# Every std/<pkg>/e2e/run_e2e.sh first (std/tls has its own spots below; see
# scripts/std-pkgs.sh): these generated lines go to a shard by a hash of their
# name and rebalance cannot move them, so at the head of the list a long one
# (std/proc) starts early in its shard's pool instead of ending it. Their stress loops run only on a pull
# request whose branch names the package (scripts/e2e-stress-env.sh).
. "$ROOT_DIR/scripts/e2e-stress-env.sh"
pion_e2e_stress_env
STD_E2E=$(sh "$ROOT_DIR/scripts/std-pkgs.sh" e2e-macos)
for STD_PKG in $STD_E2E; do
  printf 'sh "$ROOT_DIR/%s/e2e/run_e2e.sh" "$PIONC2"\n' "$STD_PKG" >> "$E2E_CMDS"
done
cat >> "$E2E_CMDS" <<'E2E'
# Each static command needs a trailing `# shard K`. e2e-shards.py rebalance adjusts these marks.
# Compile-time builtins include_str / include_bytes / pkg_version / build_define + -D (Native + Wasm32, both blob paths, error codes, CAS keys, pipeline seams).
sh "$ROOT_DIR/tests/e2e/embed_build_info/run_e2e.sh" "$PIONC2"  # shard 2
# Prebuilt native libraries (`[prebuilt.*]`, `[link.dep.<pkg>] prebuilt`): selection, placing beside the program, `objects`, failures, shared cache and `cache prune`, authorization (local `file://` archives).
sh "$ROOT_DIR/tests/e2e/prebuilt/run_e2e.sh" "$PIONC2"  # shard 2
# E2E: `pionc test --release` / `--dev` (debug_assert stripping, RC inlining, -O3 c_sources, CAS sharing & isolation).
sh "$ROOT_DIR/tests/e2e/test_release/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/p116_qbe_compile_speed_parity/run_e2e.sh" "$PIONC2"  # shard 1
# E2E: `pionc test --no-run [-o <out>]` and decoupled dependency cache (`PION_DEP_CACHE_DIR`/`PION_GIT_CACHE_DIR`/`PION_REGISTRY_CACHE_DIR`).
sh "$ROOT_DIR/tests/e2e/test_norun_and_dep_cache/run_e2e.sh" "$PIONC2"  # shard 2
# A TLS peer that stops reading for 10.6 s: only waits, so it runs beside the shard's jobs.
PION_E2E_IDLE=1 sh "$ROOT_DIR/std/tls/e2e/run_stall_e2e.sh" "$PIONC2"  # shard 2
# Several threads accept on one TLS listener, with silent clients: waits for the 10 s of a handshake.
PION_E2E_IDLE=1 sh "$ROOT_DIR/std/tls/e2e/run_accept_e2e.sh" "$PIONC2"  # shard 0
# Folded [4/6] std/* + text_stats + regex 13/13 ReDoS + init + doc, strict .pionstub, dogfood release apps, [5/6] standalone e2e, and [6/6] TLS/flagship.
sh "$ROOT_DIR/scripts/verify-all.sh" --group std_tests  # shard 2
sh "$ROOT_DIR/tests/e2e/cas_pin_and_cstub_deps/run_e2e.sh" "$PIONC2"  # shard 1
# pionc install (path / git / registry).
sh "$ROOT_DIR/tests/e2e/pkg_install/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/wave2f_bytes_be_blit/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/cache_pack_ci_and_key/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p_arr_borrow_unit_cas/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p118_qbe_jtbl_idx_and_widecmp/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p122_arm64_guarded_dispatch/run_e2e.sh" "$PIONC2"  # shard 1
# P32-B: multi-package virtual [workspace], [workspace.dependencies], { workspace = true }, shared pion.lock, CLI --package/-p.
sh "$ROOT_DIR/tests/e2e/p32b_workspace/run_e2e.sh" "$PIONC2"  # shard 2
# P97: per-process unique output staging directories (`test --jobs 4` race, same-pid leftovers, fail-fast mkdir errors).
sh "$ROOT_DIR/tests/e2e/p97_stage_dir_race/run_e2e.sh" "$PIONC2"  # shard 2
PION_SHARD=3/4 sh "$ROOT_DIR/tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh" "$PIONC2"  # shard 1
PION_SHARD=2/4 sh "$ROOT_DIR/tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh" "$PIONC2"  # shard 1
sh "$ROOT_DIR/tests/e2e/mut_global_mt_owned/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p117_qbe_counted_loop_unroll/run_e2e.sh" "$PIONC2"  # shard 0
# Wave H-2 Track H5: ARM64 far conditional branches (> +-1MB) + QBE rega cold-call seeding + cold-block layout.
sh "$ROOT_DIR/tests/e2e/p90_qbe_far_branch_rega/run_e2e.sh" "$PIONC2"  # shard 2
PION_SHARD=1/5 sh "$ROOT_DIR/tests/e2e/p91_test_runner_cli/run_e2e.sh" "$PIONC2"  # shard 2
PION_SHARD=2/5 sh "$ROOT_DIR/tests/e2e/p91_test_runner_cli/run_e2e.sh" "$PIONC2"  # shard 0
# pionc diag deps (ELF/Mach-O/PE dependency gates) + PE native-size.
sh "$ROOT_DIR/tests/e2e/diag_deps/run_e2e.sh" "$PIONC2"  # shard 1
PION_SHARD=0/4 sh "$ROOT_DIR/tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p114_qbe_jtbl_edge_spill/run_e2e.sh" "$PIONC2"  # shard 0
# P145: PIR -> QBE native (dev/--release) parity and regressions.
sh "$ROOT_DIR/tests/e2e/p145_pir_diff/run_e2e.sh" "$PIONC2"  # shard 2
# P129: Opt-Track Z1 compile speed (single frame stack for check_binary_chain / qbe_emit_binary_chain, lazy left-operand guards, inline_rc substring scans + ASCII batch line split, target reuse in build/run; 4,000-deep left / right binary trees, 1,500 mixed &&/||, 1,200-part String +, 300 `?` operands, owned String/Array left operands with `?` / `return` right operands, inline_rc RC / call-only / `call`-prefixed identifier / UTF-8 bodies; dev + --release native, ASan/LSan and Wasm32 output, host / explicit / PION_TARGET / wasm32 build and run, --emit-web-rt accept / reject, bounded host probes).
sh "$ROOT_DIR/tests/e2e/p129_compile_speed_z1/run_e2e.sh" "$PIONC2"  # shard 0
# #thread_local let: MT isolation (0 freeze, exit drops), workspace, value kinds, Wasm32, recursive init, ASan/TSan.
sh "$ROOT_DIR/tests/e2e/thread_local/run_e2e.sh" "$PIONC2"  # shard 1
# First-class cross compilation (target specs, missing-toolchain diagnostics; Zig section when zig is installed).
sh "$ROOT_DIR/tests/e2e/cross_toolchain/run_e2e.sh" "$PIONC2"  # shard 0
# P111: AArch64 seladdr local-slot [x29, #off] folding and single-use ldur/stur [base, #-1..-256] (text asm, matrix, native / qemu, Mach-O --obj == .s byte parity).
sh "$ROOT_DIR/tests/e2e/p111_arm64_addr_opts/run_e2e.sh" "$PIONC2"  # shard 1
sh "$ROOT_DIR/tests/e2e/p119_amd64_fp_rhs_load_fold/run_e2e.sh" "$PIONC2"  # shard 1
sh "$ROOT_DIR/tests/e2e/p71a_staticlib_android/run_e2e.sh" "$PIONC2"  # shard 2
# `{ std = true }` standard library shipped with the toolchain, install layout, `init --template cli`.
sh "$ROOT_DIR/tests/e2e/std_bundled/run_e2e.sh" "$PIONC2"  # shard 1
# Wave J3: first-class immutable Send sequence type ImmArray[T].
sh "$ROOT_DIR/tests/e2e/p94_imm_array/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/wave_l1b_eq_targets/run_e2e.sh" "$PIONC2"  # shard 2
# P121: constants whose initializers call functions through variables (fan-out mut slots, const-init calls / cycles / type errors, functions moved on by 5 loop kinds, QBE >64-copy parallel move; checked ConstInitPlan reuse, cold SSA + binary parity).
sh "$ROOT_DIR/tests/e2e/p121_frontend_cold_speed_opts/run_e2e.sh" "$PIONC2"  # shard 0
# Built-in profiler (`--profile`, `pionc profile summary|diff`) and benchmark harness (`pionc bench`).
sh "$ROOT_DIR/tests/e2e/test_prof_bench.sh" "$PIONC2"  # shard 0
# Wave J0: symlinked pionc self-location + atomic (temp + rename) native/Wasm32 link publishing.
sh "$ROOT_DIR/tests/e2e/p93_cli_link_symlink/run_e2e.sh" "$PIONC2"  # shard 1
# Wave H-2 Track H4: unboxed 1-based C-style unit enums + Option[UnitEnum] null niche (dev + release + ASan/LSan + Wasm32 + xpkg).
sh "$ROOT_DIR/tests/e2e/p89_unit_enum/run_e2e.sh" "$PIONC2"  # shard 2
# Wave L1-A: constant patterns, unified EIs scoping + ASan/LSan, closure fail-closed, builtin arity, test --json, struct lit & impl edit.
sh "$ROOT_DIR/tests/e2e/wave_l1a_soundness/run_e2e.sh" "$PIONC2"  # shard 2
# P100: QBE soundness (copy.c dwl phi retry/cycle, gvn.c usecls jnz vs 64-bit ret, load.c shifted-store mask, mem.c 4-byte slot l extension, copyref cnew width).
sh "$ROOT_DIR/tests/e2e/p100_qbe_soundness/run_e2e.sh" "$PIONC2"  # shard 0
# P32-A: relocatable zero-env toolchain, default ".", --help/--version, check --fix, doctor, cache/clean, remove, package-release.
sh "$ROOT_DIR/tests/e2e/p32a_toolchain/run_e2e.sh" "$PIONC2"  # shard 2
PION_SHARD=3/5 sh "$ROOT_DIR/tests/e2e/p91_test_runner_cli/run_e2e.sh" "$PIONC2"  # shard 0
# P128: Opt-Track Z2 output size (pooled runtime panic texts: 3 Pion traps in dev + --release and 15 runtime-ABI traps covering 14 of the 16 texts with exact diagnostics; runtime functions (I/O path gate, map, channel, scope, SHA-256) linked exactly when used, libpionrt.a with every declared entry point, on Linux x86_64; ELF64 `.rela` name suffix sharing and section symbols for S + A-only private literals, GOT-loaded literals keep their name, `ld -r` merged literals resolve exactly, direct object == `--emit-asm` object data and per-function literal relocations; Wasm32 Map module without `__pion_map_hash`, every body reachable, Node == native output).
sh "$ROOT_DIR/tests/e2e/p128_binary_size_opts/run_e2e.sh" "$PIONC2"  # shard 0
# Literal top-level tables are static data the linker drops when unread; unimported dependencies are never initialized.
sh "$ROOT_DIR/tests/e2e/p_pkg_const_dead_strip/run_e2e.sh" "$PIONC2"  # shard 2
# Wave I3: zero-byte math primitives, exact Double::to_string, panic path sanitization & Web Wasm host bridge.
sh "$ROOT_DIR/tests/e2e/p92_math_wasm_paths/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p77_views_and_lib_os/run_e2e.sh" "$PIONC2"  # shard 1
sh "$ROOT_DIR/tests/e2e/cas_orphan_gc_and_quota/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/diag_compile/run_e2e.sh" "$PIONC2"  # shard 1
# Opt-in fail-open HTTP remote shared CAS (PION_REMOTE_CAS_URL).
sh "$ROOT_DIR/tests/e2e/remote_cas/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/upstream_monos/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p_threaded_jtbl/run_e2e.sh" "$PIONC2"  # shard 0
PION_SHARD=4/5 sh "$ROOT_DIR/tests/e2e/p91_test_runner_cli/run_e2e.sh" "$PIONC2"  # shard 1
# Wave I1 / p91_test_runner_cli (5 shards) + cas_orphan_gc_and_quota.
PION_SHARD=0/5 sh "$ROOT_DIR/tests/e2e/p91_test_runner_cli/run_e2e.sh" "$PIONC2"  # shard 1
sh "$ROOT_DIR/tests/e2e/p_weak_ref/run_e2e.sh" "$PIONC2"  # shard 1
# test "..." (w : World) native + wasm32, per-package test env, [test] build_bin, no_io, snapshots.
sh "$ROOT_DIR/tests/e2e/test_world/run_e2e.sh" "$PIONC2"  # shard 2
# P130: native data layout, SSA, output, ASan and entry-symbol checks.
sh "$ROOT_DIR/tests/e2e/p130_real_workload_data_opts/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/p76_value_key_map/run_e2e.sh" "$PIONC2"  # shard 2
# P113: AMD64 movaps XMM copies + grouped-conversion xorps + cvtsi2{ss,sd}{l,q} text width (Native + Wasm32 + ASan, --obj == as, C driver).
sh "$ROOT_DIR/tests/e2e/p113_amd64_fp_dep_and_cvt_width/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/p74e_cli_cas_hygiene/run_e2e.sh" "$PIONC2"  # shard 1
# Wave G2: compact 4-byte Array/FixedArray of Int/UInt/Char (Native + ASan + Wasm32).
sh "$ROOT_DIR/tests/e2e/p85_compact_4b_arr/run_e2e.sh" "$PIONC2"  # shard 2
# Deterministic O(N^2) scaling gate & anti-silent-serial parallel contract gate.
sh "$ROOT_DIR/tests/e2e/scale_and_parallel_gate/run_e2e.sh" "$PIONC2"  # shard 0
# Channel::try_drain batch receive (dev, release, Wasm32 SSA/JS, alloc/rc balance, ASan, TSan, diagnostics).
sh "$ROOT_DIR/tests/e2e/channel_try_drain/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/scripts/verify-all.sh" --group flagship_https_station  # shard 2
# Cross-process CAS flock singleflight & large-ancestor parallel sibling dispatch.
sh "$ROOT_DIR/tests/e2e/cas_singleflight/run_e2e.sh" "$PIONC2"  # shard 2
# Wave K1-A: Windows COFF per-symbol section GC, same-section jump tables, Mach-O .subsections_via_symbols & c_sources sections.
sh "$ROOT_DIR/tests/e2e/p98_section_gc/run_e2e.sh" "$PIONC2"  # shard 1
# Only what depends on this host (scripts/test-setup-pion-ci.sh host_sections: the unzip shim on its shell and
# filesystem, a real pionc's cache contract); the logic sections run on Linux (test-linux.sh, CI lint step).
PION_SETUP_TEST_ONLY=host PION_TEST_REAL_PIONC="$PIONC2" sh "$ROOT_DIR/scripts/test-setup-pion-ci.sh"  # shard 1
# E2E: `[dev-dependencies]` (test-only loading, production exclusion, E_DEV_DEPENDENCY_IMPORT, pion.lock, add --dev/update/remove).
sh "$ROOT_DIR/tests/e2e/p_dev_dependencies/run_e2e.sh" "$PIONC2"  # shard 1
# Mutex[MutableStruct] + unlock(v) + update(f) under OS threads (dev, release, Wasm32, ASan, TSan) + L_MUTEX_LOCK_UNBALANCED.
sh "$ROOT_DIR/tests/e2e/mutex_struct_update/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/simd_bytes/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p85_bytes_bce/run_e2e.sh" "$PIONC2"  # shard 1
sh "$ROOT_DIR/tests/e2e/p107_qbe_codegen_fixes/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/scripts/verify-all.sh" --group standalone_e2e  # shard 2
sh "$ROOT_DIR/tests/e2e/p75b_simd_primitives/run_e2e.sh" "$PIONC2"  # shard 2
# Skip 41s arm64_win seed compile on macOS (seed --seh check runs in scripts/test-linux.sh on Linux x86_64/ARM64;
# Windows ARM64 covers the compiler via native self-hosting). Keep all 6 BSD awk mutants + fixture/pionc checks.
P124_SKIP_SEED=1 sh "$ROOT_DIR/tests/e2e/p124_arm64_win/run_e2e.sh" "$PIONC2"  # shard 2
# Track P3b: explicit single-symbol `pub use pkg::Symbol [as Alias]` re-exports (dev, --release, Wasm32, strict stubs, fmt/lint/query, negatives).
sh "$ROOT_DIR/tests/e2e/p_pub_use/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p159_sroa_rc_sret_result/run_e2e.sh" "$PIONC2"  # shard 1
# Translation validation of QBE's SSA optimisations (tools/qbe_tv): every function of
# the real `qbe -d MG` traces validated by the strict checker, tampered traces and
# adversarial miscompilations rejected.
sh "$ROOT_DIR/scripts/test-tv.sh" "$PIONC2" "$OUT_DIR/qbe"  # shard 2
sh "$ROOT_DIR/tests/e2e/w1b_rgba8_kernels/run_e2e.sh" "$PIONC2"  # shard 2
# P26-A: native link ([link]/[link.macos]/[link.linux], c_sources .c/.cc, objects .a, search_paths, rpaths, frameworks, pionc test).
sh "$ROOT_DIR/tests/e2e/native_link/run_e2e.sh" "$PIONC2"  # shard 1
# LIBRARY_PATH static archives in the nativebin/testbin CAS (Apple clang + ld64: universal archives, LC_LINKER_OPTION, .tbd/.dylib).
sh "$ROOT_DIR/tests/e2e/libpath_bin_cache/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/std/tls/e2e/run_server_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/p74a_topo_init_and_variant/run_e2e.sh" "$PIONC2"  # shard 0
# P105: AArch64 private spill-slot stp/ldp pairing (arm64_slotpair unit test, text asm, qemu / native Mach-O --obj).
sh "$ROOT_DIR/tests/e2e/p105_arm64_spill_pairs/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/scripts/verify-all.sh" --group dogfood_apps  # shard 0
# Phase 0: seeded 5-way differential PIR correctness oracle (dev/release/wasm32/ASan-dev/ASan-rel + cold/warm stub & concurrent CAS parity).
sh "$ROOT_DIR/tests/e2e/pir_diff_oracle/run_e2e.sh" "$PIONC2"  # shard 0
# P85: Hardware ROR + primitive bit-counting methods + struct/enum method call arity check.
sh "$ROOT_DIR/tests/e2e/p85_ror_bitops/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p75a_compact_i8_f32/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p87_st_frozen_rc/run_e2e.sh" "$PIONC2"  # shard 1
sh "$ROOT_DIR/tests/e2e/mt_inline_rc/run_e2e.sh" "$PIONC2"  # shard 1
# E2E: `[link.<target>]`, `[link.test]`, `[link.test.<os>]`, `[link.test.<target>]` native link sections.
sh "$ROOT_DIR/tests/e2e/p_link_test_section/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/p_w2b_const_jtbl/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p146_fp_round_native_wasm/run_e2e.sh" "$PIONC2"  # shard 1
# Wave I2: *_data_ptr static E_TEMP_DATA_PTR guard + slot pinning (dev + release + ASan/LSan).
sh "$ROOT_DIR/tests/e2e/p91_data_ptr_safety/run_e2e.sh" "$PIONC2"  # shard 0
# Site: SSG and page check. Chrome layout runs in site.yml and the daily backstop.
SITE_SKIP_LAYOUT=1 sh "$ROOT_DIR/site/run_e2e.sh" "$PIONC2"  # shard 2
# P33-B: multi-package incremental CAS for `pionc check` (.pionsig/.pionstub) & `pionc build --target wasm32` (.ssa/.wasm).
sh "$ROOT_DIR/tests/e2e/p33b_incremental_cas/run_e2e.sh" "$PIONC2"  # shard 1
sh "$ROOT_DIR/tests/e2e/p101_map_init_arg_order/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/borrow_oi_nonflat/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/std/tls/e2e/run_verify_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/aot_script_mode/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/p74f_xpkg_pod_borrow_soundness/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p137_rc_crossblock_borrow/run_e2e.sh" "$PIONC2"  # shard 0
# Wave H-1: QBE spill/rega RSS + caller inline budget, ST frozen shared_rc + inline_rc upgrade, mut/chained borrow + scoped move-out.
sh "$ROOT_DIR/tests/e2e/p86_qbe_rss_budget/run_e2e.sh" "$PIONC2"  # shard 2
# E2E: native bitmask batch RC (`pion_rc_inc_mask` / `pion_rc_dec_mask`) for slot drops & struct literals/updates.
sh "$ROOT_DIR/tests/e2e/p136_rc_batch_mask/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/simd_f32v/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/p1d2_sret_tuple_res/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/scope_inline_return/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/p138_struct_reuse_and_st_frozen_rc/run_e2e.sh" "$PIONC2"  # shard 1
sh "$ROOT_DIR/tests/e2e/p139_global_borrow_and_index_proj/run_e2e.sh" "$PIONC2"  # shard 2
# P131: owned left operands of `if` / `while` condition comparisons held across an early-exiting right operand (qbe_emit_cond_branch_leaf; String == / != / < / >=, loop break / continue, `?`, Array[Int], #derive(Eq) struct / enum with String fields, StrView, a left operand that leaves itself; dev + --release native, ASan/LSan and Wasm32 exact output).
sh "$ROOT_DIR/tests/e2e/p131_cond_branch_rc_guard/run_e2e.sh" "$PIONC2"  # shard 1
# P30-H: cross-pkg generic Mutex[Array[Ev]] / Channel[Cmd] deep-freeze under real OS threads (release + ASan + TSan).
sh "$ROOT_DIR/tests/e2e/p30h_crosspkg_mt_deep_freeze/run_e2e.sh" "$PIONC2"  # shard 0
# P133: `for i in a..<b` whose body shadows `i` pops the body scope before incrementing the loop counter (dev + --release native, ASan/LSan, Wasm32).
sh "$ROOT_DIR/tests/e2e/p133_for_range_shadow/run_e2e.sh" "$PIONC2"  # shard 0
# P142: link-level early cutoff (byte-identical objects reuse the executable; shifted panic lines relink).
sh "$ROOT_DIR/tests/e2e/p142_link_content_cutoff/run_e2e.sh" "$PIONC2"  # shard 1
sh "$ROOT_DIR/tests/e2e/p27c1_crosspkg_clo_intmap_eq/run_e2e.sh" "$PIONC2"  # shard 1
# `Bytes` / `BytesView` value equality + built-in `Eq` bound (dev, --release, wasm32, ASan).
sh "$ROOT_DIR/tests/e2e/bytes_eq/run_e2e.sh" "$PIONC2"  # shard 1
# P135: QBE TCO / TRMA / single-push scanners cover every Stmt (dev + --release native, ASan/LSan, Wasm32).
sh "$ROOT_DIR/tests/e2e/p135_sforrange_scanners/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/p82a_wasm_arr_clear_f32_push/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/p73_deep_rc_drop/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p1d1_packed_opt_res/run_e2e.sh" "$PIONC2"  # shard 1
# P102: QBE codegen optimizations (test %r,%r, SIB shl folding + disp32/CAddr guards, short rel8, multi-byte NOP, acc imm32, arm64 stp/ldp).
sh "$ROOT_DIR/tests/e2e/p102_qbe_codegen_opts/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/p143_struct_parent_first_alloc/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/p144_cmp_index_proj_borrow/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/closure_early_ret_and_infer/run_e2e.sh" "$PIONC2"  # shard 2
# Wave J1: 51e links the native ASan objects in both modes.
PION_J1_RC_ONLY=1 PION_SHARD=2/6 sh "$ROOT_DIR/tests/e2e/wave_j1_soundness/run_e2e.sh" "$PIONC2"  # shard 2
# P30-A: Bugs #9-#13 (Array/FixedArray::contains, tuple-Option-if match, E_CAPTURE_MUT_ASSIGN, Float bare lits, \u{...} escapes; native + ASan + Wasm32).
sh "$ROOT_DIR/tests/e2e/p30a_bugs9_to_13/run_e2e.sh" "$PIONC2"  # shard 1
# Supplementary objects (`--profile` build modes) key like QBE objects: another MACOSX_DEPLOYMENT_TARGET never reuses one.
sh "$ROOT_DIR/tests/e2e/cas_supplement_obj/run_e2e.sh" "$PIONC2"  # shard 1
# P31-A: -> Unit tail discard, struct TFn field direct call, local closure let mut auto-boxing, Array/Map::with_capacity (native + ASan/LSan + Wasm32).
sh "$ROOT_DIR/tests/e2e/p31a_ergonomics/run_e2e.sh" "$PIONC2"  # shard 1
sh "$ROOT_DIR/tests/e2e/p141_closure_deep_freeze/run_e2e.sh" "$PIONC2"  # shard 0
# P32-C: amd64_sysv direct ELF64 XMM stack-arg encoding (>8 Double/Float + mixed GPR/XMM).
sh "$ROOT_DIR/tests/e2e/p32c_abi_fp_stack/run_e2e.sh" "$PIONC2"  # shard 1
# P79: QBE ARM64 fcsel/csel branchless if-conversion + ops.h xsel* widening + NaN soundness.
sh "$ROOT_DIR/tests/e2e/p79_qbe_fcsel/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/scripts/verify-all.sh" --group strict_stub  # shard 0
# QBE .rodata / .bss data section governance (per-symbol GC-able .rodata, zero-fill .bss, --gc-sections/-dead_strip dead string removal, relocated vtable/i32_literal_tables safety, multi-target asm/ELF64 .o, Wasm32 parity).
sh "$ROOT_DIR/tests/e2e/qbe_rodata_bss/run_e2e.sh" "$PIONC2"  # shard 1
# P26-B: C callbacks (extern "C" fn body + c_fn_ptr), zero-copy FFI/math/StringBuilder, cross-pkg generic Option mono & private exports.
sh "$ROOT_DIR/tests/e2e/p26b_ffi_generics/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/p27c2_float_uint_fixedarray/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/tests/e2e/p88_borrow_moveout/run_e2e.sh" "$PIONC2"  # shard 1
# P30-B: single-thread RC fast path, borrow RC elision + adversarial ASan/LSan, Bug #15 unannotated closure param infer.
sh "$ROOT_DIR/tests/e2e/p30b_rc_borrow_perf/run_e2e.sh" "$PIONC2"  # shard 2
# First-class extern "C" fn values (local, cross-package, mono_pkg, all C ABI types + void return).
sh "$ROOT_DIR/tests/e2e/extern_fn_value/run_e2e.sh" "$PIONC2"  # shard 0
sh "$ROOT_DIR/tests/e2e/p120_win64_xmm_callee_saved/run_e2e.sh" "$PIONC2"  # shard 1
# P78: arm64_apple far (>32 KB) 64-bit spill slot store must not truncate via `fmov s31, w17`.
sh "$ROOT_DIR/tests/e2e/p78_qbe_arm64_bigframe_spill/run_e2e.sh" "$PIONC2"  # shard 2
sh "$ROOT_DIR/examples/wasm_plugin/run_e2e.sh" --js-only "$PIONC2"  # shard 0
# P68-B: QBE load.c/fold.c CAddr cross-type cast regression (enum String vs Double dead branch + direct cast).
sh "$ROOT_DIR/tests/e2e/p68b_qbe_caddr_cast/run_e2e.sh" "$PIONC2"  # shard 1
E2E
cat >> "$E2E_CMDS" <<'E2E'
sh "$ROOT_DIR/tests/e2e/p27b_freeze_named_args/run_e2e.sh" "$PIONC2"  # shard 2
E2E
# macOS E2E per pull request keeps every suite that can tell something on macOS that the
# Linux x86_64 and Linux ARM64 lists cannot (rules in docs/ci-template.md,
# "which E2E suites run on macOS"). The suites below were read whole and moved off it, each with
# its reason: `# offload S` (what it checks and why that does not depend on the host), `# offload R`
# (a runtime word matched, nothing native runs it as the thing under test) or `# offload split`
# (the host-independent sections of a suite that stays in the macOS list). They run on macOS in
# the full local gate (no flags) and in CI once a day (.github/workflows/macos-backstop.yml,
# `--e2e-offloaded`); a suite red there moves back above. `python3 scripts/e2e-shards.py check`
# checks both Linux lists (for site layout, the dedicated Linux site workflow).
# Start long jobs first in the daily pool. Use hosted run 48925492111
# and estimates for new commands and the parts left after the merge checks.
E2E_OFFLOAD="$RT_LOG_DIR/e2e_offload.txt"
: > "$E2E_OFFLOAD"
cat >> "$E2E_OFFLOAD" <<'E2E'
# P29-C: zero-toolchain WebAssembly (--target wasm32 + runtime/pion_wasm_rt.mjs + 4 V1 benchmarks in Node.js).
# offload R: the Wasm32 target (run_e2e.sh:25-26); its native runs, SIMD / parsing included (:9808-9813), are the reference output for the Wasm32 results
sh "$ROOT_DIR/tests/e2e/p29c_wasm32/run_e2e.sh" "$PIONC2"
# pionc add / update against an offline git-index registry.
# offload R: package-manager behaviour (run_e2e.sh:2-11); its one runtime feature, sleep_ms (:1526), is in a case that runs only where `unshare` works (:1519, Linux)
sh "$ROOT_DIR/tests/e2e/pkg_cli/run_e2e.sh" "$PIONC2"
# offload split: the sections p120 skips in the macOS list (PION_P120_ALL: QBE text / object
# checks for fixed targets, and the sanitized QBE replay, here on an Apple host); its native
# arm64_apple section stays in the macOS list
PION_P120_ALL=1 sh "$ROOT_DIR/tests/e2e/p120_win64_xmm_callee_saved/run_e2e.sh" "$PIONC2"
# offload split: P145 Wasm32 and Node comparisons. Both native modes and PIR settings stay above.
PION_P145_ALL=1 sh "$ROOT_DIR/tests/e2e/p145_pir_diff/run_e2e.sh" "$PIONC2"
# Track 48 Phase 1: reach-v1 sidecars and pionc test --write-reach / --affected-from / --explain.
sh "$ROOT_DIR/tests/e2e/p_reach_affected_tests/run_e2e.sh" "$PIONC2"
# offload R: `pionc docs --json` and gen-docs-index.py on text (check.py:20-34,42); nothing is built, the runtime words are docs text
sh "$ROOT_DIR/tests/e2e/pionc_docs/run_e2e.sh" "$PIONC2"
# offload split: Wave J1 2/6 checks closure and initializer semantics by output and diagnostics. Keep 51e native + ASan above.
PION_SHARD=2/6 sh "$ROOT_DIR/tests/e2e/wave_j1_soundness/run_e2e.sh" "$PIONC2"
# E2E: batched + parallel `pionc test --target wasm32` (fresh instance per test, deterministic order, crash fallback).
# offload S: Wasm32 only (`--target wasm32` builds and Node runs, run_e2e.sh:184-191,257-298; the extern "C" at :51 binds the Wasm host import); nothing native
sh "$ROOT_DIR/tests/e2e/wasm_test_batch/run_e2e.sh" "$PIONC2"
# offload S: run_e2e.sh:52-95,249-258,8257-8304 check short-circuit results and name shadowing via exit codes and diagnostics, independent of the host.
PION_SHARD=0/6 sh "$ROOT_DIR/tests/e2e/wave_j1_soundness/run_e2e.sh" "$PIONC2"
# E2E: `pionc test --deps <root>...` tests a package shared by several roots once (identity = canonical dir + resolved test graph).
# offload S: run_e2e.sh:59-116,207-241,243-292 check dependency order, lock pins and Git checkout dedup by JSON. Lines 90-95 count preparations only.
sh "$ROOT_DIR/tests/e2e/test_deps_multiroot_dedup/run_e2e.sh" "$PIONC2"
# offload split: non-Apple checking QBE replays (Apple oracles and all clang probes stay above)
PION_P116_ALL=1 sh "$ROOT_DIR/tests/e2e/p116_qbe_compile_speed_parity/run_e2e.sh" "$PIONC2"
# CLI input contract: `.pionstub` / `.pionsig` paths are rejected as source (E_INTERNAL_ARTIFACT_INPUT); stray stubs in packages are never collected.
# offload S: the CLI's `.pionstub` / `.pionsig` input contract (run_e2e.sh:2-13); native builds (:132-171) only show accepted inputs still work
sh "$ROOT_DIR/tests/e2e/cli_reject_internal_artifacts/run_e2e.sh" "$PIONC2"
# offload S: run_e2e.sh:263-285,5695-5745,8392-8425 check default arguments, deep calls and cycle diagnostics. Source edits change values, no native identity check.
PION_SHARD=1/6 sh "$ROOT_DIR/tests/e2e/wave_j1_soundness/run_e2e.sh" "$PIONC2"
# offload S: run_e2e.sh:529-660,2375-2420,8678-8681 check character and closure semantics, a 65-step Wasm dependency chain and enum resolution via program results.
PION_SHARD=4/6 sh "$ROOT_DIR/tests/e2e/wave_j1_soundness/run_e2e.sh" "$PIONC2"
# offload R: run_e2e.sh:8236-8252 use a single-thread AtomicInt to observe initializer order after an edit. Lines 8779-8792 check SSA loop placement.
PION_SHARD=5/6 sh "$ROOT_DIR/tests/e2e/wave_j1_soundness/run_e2e.sh" "$PIONC2"
# Trait method labels / `opt?` resolved against the trait on every call path, no trait method defaults (Native + Wasm32, ASan/LSan, workspace, fail-closed declarations, impls and calls, extract-lean).
# offload R: trait-default semantics (run_e2e.sh:2-24); `scope` appears only in a program that must fail to check (:96-104,141); ASan parity is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/p_trait_method_defaults/run_e2e.sh" "$PIONC2"
# P108: QbeReadPair hoisted pair headers/bounds & bounded memchr byte scan.
# offload S: QbeReadPair / memchr byte scan, checked in the SSA and by exact output, native == Wasm32 (run_e2e.sh:2-8; native runs :25,27 only produce the output compared)
sh "$ROOT_DIR/tests/e2e/p108_read_pair_and_byte_scan/run_e2e.sh" "$PIONC2"
# offload split: the sections p118 skips in the macOS list (PION_P118_ALL, as for p120)
PION_P118_ALL=1 sh "$ROOT_DIR/tests/e2e/p118_qbe_jtbl_idx_and_widecmp/run_e2e.sh" "$PIONC2"
# offload split: P29A fixed-target ELF and COFF objects. Keep the Darwin AR override, cross archives and Xcode links above.
PION_P29A_ALL=1 sh "$ROOT_DIR/tests/e2e/p29a_multi_target/run_e2e.sh" "$PIONC2"
# offload split: synthetic ELF/Mach-O/PE format, readelf/objdump differential, and mutation checks (PION_DIAG_DEPS_ALL). Host executable --allow-system and std C glue attribution stay above.
PION_DIAG_DEPS_ALL=1 sh "$ROOT_DIR/tests/e2e/diag_deps/run_e2e.sh" "$PIONC2"
# offload S: run_e2e.sh:454-526,7133-7143,8568-8594 check Bool conversions, trait dispatch SSA and shadowed constructor results across edits.
PION_SHARD=3/6 sh "$ROOT_DIR/tests/e2e/wave_j1_soundness/run_e2e.sh" "$PIONC2"
# P134: QBE generic eq/arith single-scan O(V+E) reverse propagation, canonical mono_pkg normalization & fail-closed ICE on unresolved bindings (4-mode native/wasm32 dev/release + frontend diag + backend ICE).
# offload S: default-argument / alias semantics across packages, by output, native == Wasm32 (run_e2e.sh:13-22; native :361,367,424)
sh "$ROOT_DIR/tests/e2e/p134_qbe_soundness/run_e2e.sh" "$PIONC2"
# offload S: the Android TLS backend (std/tls/csrc/tls_android.c) through a host JDK's SSLEngine
# (run_android_jvm_e2e.sh:1-14); the code under test is Android's, the host only supplies a JVM
# (it picks the JNI header directory by OS, :61-65); per PR it runs on Linux with a JDK required
sh "$ROOT_DIR/std/tls/e2e/run_android_jvm_e2e.sh"
# P124: counted-fill length immediate for fresh local Array[Int] (qbe_record_counted_fill; 18 programs in --release and dev: immediate-only bounds checks for single / multi-array / empty fills, header length kept on alias, push, pop, capturing closure, mut and call arguments, shadowing incl. inside a while body that reads the outer array first; exact exit / stdout / stderr vs a plain-array reference incl. SIGABRT traps at -1, 37, 100 and 0 of 0).
# offload S: counted-fill length immediates, checked in the SSA (run_e2e.sh:2-27; check.py) plus output (native :46)
sh "$ROOT_DIR/tests/e2e/p124_counted_array_length/run_e2e.sh" "$PIONC2"
# Static (no `self`) trait methods: `T::m(...)` through bounds and `Type::m(...)` on impl targets (Native + Wasm32, ASan/LSan, workspace, mut_global).
# offload R: static trait methods and E_NOT_SEND (run_e2e.sh:2-16); the one native run of a spawning program (:95-96) only shows it builds and runs
sh "$ROOT_DIR/tests/e2e/p_static_trait_methods/run_e2e.sh" "$PIONC2"
# offload S: `pionc query analyze --json` only (run_e2e.sh:39,107,140); nothing is built
sh "$ROOT_DIR/tests/e2e/query_analyze/run_e2e.sh" "$PIONC2"
# P115: cross-package struct literal type probe uses canonical package ids (method symbols, SSA + Native + Wasm32).
# offload S: canonical package ids in method symbols, checked in the SSA text (run_e2e.sh:2-20) plus output, native == Wasm32 (:70,88,105,119)
sh "$ROOT_DIR/tests/e2e/p115_cross_pkg_struct_lit_probe/run_e2e.sh" "$PIONC2"
# offload split: P130 Node output and Wasm data segments. Native SSA, ASan, C links and archive comparisons stay above.
PION_P130_ALL=1 sh "$ROOT_DIR/tests/e2e/p130_real_workload_data_opts/run_e2e.sh" "$PIONC2"
# P125: native String slice spans + scalar Map[String, Int|Int64] entries + managed String file reads (6 programs in --release and dev: exact exit status / stdout / stderr, slice-panic side-effect traces, call-mutated map fallback, 5 file kinds vs fs_read_bytes, SSA primitive presence).
# offload R: Channel appears in run_e2e.sh:3 only. Lines 40-48,145-156 and check.py:27-81 check SSA, values, panic order, file bytes and zero live allocations.
sh "$ROOT_DIR/tests/e2e/p125_string_span_map_entry/run_e2e.sh" "$PIONC2"
# offload S: the `check --server` protocol and diagnostics (run_e2e.sh:11); native builds (:463-518, ASan :514-520) only confirm checked programs build
sh "$ROOT_DIR/tests/e2e/pionc_check_server/run_e2e.sh" "$PIONC2"
# offload S: diagnostics from stubs against sources (probe.py) and after a dependency moved (stale.py); its 6 builds only confirm cache hits
sh "$ROOT_DIR/tests/e2e/check_stub_parity/run_e2e.sh" "$PIONC2"
# offload S: enum / Result SROA by output and the SSA (run_e2e.sh:2-14; native :320-343); ASan is a by-the-way memory check (:338-347)
sh "$ROOT_DIR/tests/e2e/p85_enum_sroa/run_e2e.sh" "$PIONC2"
# P123: amd64_sysv release guarded Array[Int] exchange (qbe_emit_guarded_exchange; @exchange_ structure on 6 targets + dev, 614 edge cases vs reference in --release and dev, 4 checked-loop SIGABRT traps with exact index, fannkuchredux = C with one 8-instruction exchange loop).
# offload S: an amd64_sysv --release rewrite (run_e2e.sh:2-29); its native run happens only on x86-64 Linux (:44-48), elsewhere it checks output
sh "$ROOT_DIR/tests/e2e/p123_amd64_guarded_exchange/run_e2e.sh" "$PIONC2"
# offload R: the spawn / scope / Channel / Mutex programs only go through `pionc check` (run_e2e.sh:113-114,125,162,169,209); nothing is built
sh "$ROOT_DIR/tests/e2e/mut_global_workspace/run_e2e.sh" "$PIONC2"
# offload split: standalone x86 text and ELF checker cases (Darwin assembler, objdump and sanitizers stay above)
PION_P119_ALL=1 sh "$ROOT_DIR/tests/e2e/p119_amd64_fp_rhs_load_fold/run_e2e.sh" "$PIONC2"
# P32-D: external path/git deps inherit `{ workspace = true }` from their own enclosing [workspace], never the consumer's.
# offload S: `{ workspace = true }` resolution across workspaces (run_e2e.sh:2-14); builds (:103-133) and the symlinked member (:242-249) go through pionc's own path logic, which has no Darwin branch
sh "$ROOT_DIR/tests/e2e/p32d_external_ws_dep/run_e2e.sh" "$PIONC2"
# P126: Opt-Track X1 ecosystem codegen (cross-file immediately consumed Result/Option through scalar slots incl. ByteReader receiver writes, early Err, caller shadowing and argument `?`; immediately destructured 2-5 field primitive tuples in private stack slots, escaping / object-field tuples keep the heap box; fixed FixedArray / ImmArray literal table aliases check bounds against the literal length, shadowing / `let mut` / Array keep the header; native dev + --release SSA guards and exact output, Wasm32 dev + --release output).
# offload S: Result / tuple / FixedArray unboxing, checked in the SSA and by output, native == Wasm32 (run_e2e.sh:2-25; native :52,101)
sh "$ROOT_DIR/tests/e2e/p126_ecosystem_unbox_fixed_len/run_e2e.sh" "$PIONC2"
# offload S: `.to_string(radix=)` output, native == Wasm32 byte for byte (run_e2e.sh:2-10; native :136)
sh "$ROOT_DIR/tests/e2e/p140_int_to_string_radix/run_e2e.sh" "$PIONC2"
# offload split: non-Apple register dumps and five amd64_sysv dump mutations (all sanitizer replays stay above)
PION_P114_ALL=1 sh "$ROOT_DIR/tests/e2e/p114_qbe_jtbl_edge_spill/run_e2e.sh" "$PIONC2"
# offload S: Wasm32 +simd128 only (run_e2e.sh:281-408; the extern "C" at :355 is a Wasm export); nothing native
sh "$ROOT_DIR/tests/e2e/w1a_wasm_simd128/run_e2e.sh" "$PIONC2"
# offload S: scalar packing and value identity by output and exact alloc counts, native == Wasm32 (run_e2e.sh:2-5; native :617,621,714,717,767)
sh "$ROOT_DIR/tests/e2e/p1_packed_val_unbox/run_e2e.sh" "$PIONC2"
# offload S: language and CLI diagnostics (run_e2e.sh:16-18); native runs (:171-253) only confirm accepted programs
sh "$ROOT_DIR/tests/e2e/p72b_lang_cli/run_e2e.sh" "$PIONC2"
# offload S: frontend fixes (tuple match, builtin precedence, E_DUP_DEF, panic text), native == Wasm32 (run_e2e.sh:2-4; native :188,230)
sh "$ROOT_DIR/tests/e2e/p71b_invar_fixes/run_e2e.sh" "$PIONC2"
# Package-level `[no_io]` / `[render_thread] enabled = true` zero-`World` gate (check/fmt/lint/test/run).
# offload R: `#no_io` packages (run_e2e.sh:4-12); the one native run (:187) only shows the app builds and prints its value
sh "$ROOT_DIR/tests/e2e/pkg_no_io/run_e2e.sh" "$PIONC2"
# `pionc check --include-tests`: test files checked as `pionc test` compiles them, the unchecked-file count otherwise.
# offload S: run_e2e.sh:70-124,136-181 check front-end diagnostics and invalidation after edits with pionc check. Cache checks concern the front end only.
sh "$ROOT_DIR/tests/e2e/check_include_tests/run_e2e.sh" "$PIONC2"
# offload S: which tracked projects `check|lint|test --workspace` name as not covered; the git index is read the same on every host.
sh "$ROOT_DIR/tests/e2e/unlisted_projects/run_e2e.sh" "$PIONC2"
# offload S: `pionc diag wasm-size --json` (check.py:66); nothing native
sh "$ROOT_DIR/tests/e2e/diag_wasm_size/run_e2e.sh" "$PIONC2"
# offload S: saturating float-to-int, native == Wasm32 bit for bit (run_e2e.sh:2-7; native :197,201); arm64 lowering is checked natively by Linux ARM64 too
sh "$ROOT_DIR/tests/e2e/p74d_float_to_int_sat/run_e2e.sh" "$PIONC2"
# offload S: flat-POD zero boxing, checked in the SSA plus checksums (run_e2e.sh:2-12; native :146-402)
sh "$ROOT_DIR/tests/e2e/p72a_flat_pod_opt/run_e2e.sh" "$PIONC2"
# String literal `\xHH` raw bytes never alias `U+E080..U+E0FF` scalars, incl. across `.pionstub` (dev, --release, wasm32).
# offload S: `\xHH` literal bytes, native == Wasm32 byte for byte (run_e2e.sh:2-6; native :38)
sh "$ROOT_DIR/tests/e2e/str_lit_raw_bytes/run_e2e.sh" "$PIONC2"
# Track P3: opt-in single-hop `#into` converters and `into` parameter modifier (Native + Wasm32).
# offload S: `#into` parameters and `?` conversions, native == Wasm32 (run_e2e.sh:4-12; native :345-362)
sh "$ROOT_DIR/tests/e2e/p_into_callsite/run_e2e.sh" "$PIONC2"
# Options a command would ignore are refused (query kinds, check --server, test --isolate --no-run).
# offload S: run_e2e.sh:37-38,41-72 check CLI flag rejection, text and JSON diagnostics with a trivial test input.
sh "$ROOT_DIR/tests/e2e/cli_no_silent_flags/run_e2e.sh" "$PIONC2"
# offload S: python3 checks of docs/cli-guide.md and the cli_rosetta sources (run_e2e.sh:12-15); nothing is built (the online tests/e2e/cli_examples runs only in .github/workflows/ecosystem-online.yml)
sh "$ROOT_DIR/tests/e2e/cli_guide_snippets/run_e2e.sh" "$PIONC2"
# `#into` on generic targets (`into key : Live[K]`) and leading-dot variants through one hop.
# offload S: `#into` conversions, native == Wasm32 (run_e2e.sh:4-14; native :209,217)
sh "$ROOT_DIR/tests/e2e/p_into_generic_dot/run_e2e.sh" "$PIONC2"
# P95: Wasm32 nested-loop outlining writes back inner-loop-only read+write slots (Native == Wasm32, Debug + --release).
# offload S: Wasm32 nested-loop outlining; the native runs (run_e2e.sh:21-22) are the reference output
sh "$ROOT_DIR/tests/e2e/p95_wasm_nested_loop_liveout/run_e2e.sh" "$PIONC2"
# Built-in independent linter (`pionc lint` + transactional `--fix`).
# offload S: `pionc lint` front-end JSON diagnostics and `--fix` idempotency (run_e2e.sh:2-10); its native runs (13d, 13f) only compare a program's output before and after a rewrite, by release points that are the same on every target (SPEC.md §3.3)
sh "$ROOT_DIR/tests/e2e/pionc_lint/run_e2e.sh" "$PIONC2"
# P132: `x % 2^k == 0` evaluates `x` once, folds only divisors the operand width represents (qbe_try_emit_mod_pow2_eq_zero; every power-of-two divisor of 6 integer types over all 8-bit values and wide boundaries, side-effecting operands, `if` and value contexts incl. an operand that leaves; narrowed-to-0 divisors match a variable divisor), and `break` / `continue` are E_TYPE_MISMATCH outside a loop body (incl. every `while` / C-style `for` condition and step) while nested loop init / bounds / iterables leave / continue the enclosing loop (dev + --release native, ASan/LSan, Wasm32; `pionc check` negatives).
# offload S: `x % 2^k == 0` lowering and `break`/`continue` outside loops, native == Wasm32 (run_e2e.sh:2-30); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/p132_mod_pow2_loop_break/run_e2e.sh" "$PIONC2"
# Constant initialization order through callables stored in constants (`(C.f)()`, nested fields, struct spreads, tuple / array closures, fields passed as arguments, methods calling a field of `self`, `for` over constant arrays; one file and multi-file, cold / incremental / PION_SIG_VERIFY_DEMAND=1, native dev + --release and Wasm32; cycles are E_CONST_CYCLE).
# offload S: constant-initialization order through callables and E_CONST_CYCLE, native == Wasm32 (run_e2e.sh:2-12)
sh "$ROOT_DIR/tests/e2e/cfdef_closure_const_init/run_e2e.sh" "$PIONC2"
# P96: stack-promoted POD structs & StrView/BytesView carry 24B immortal PionHeader across multi-hop RC calls.
# offload S: stack-promoted POD structs and `val struct` heap-alloc rules, native == Wasm32 (run_e2e.sh:2-13); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/p96_pod_stack_rc_soundness/run_e2e.sh" "$PIONC2"
# P110: generic fns / static methods as first-class values (mono / `%tp_*` wrappers) + `is` binding shadowing in the codegen probe (SSA + Native + Wasm32 + ASan, cross-package).
# offload S: generic fn values and `is` shadowing, checked in SSA and output, native == Wasm32 (run_e2e.sh:2-8); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/p110_fnval_flat_and_is_shadow/run_e2e.sh" "$PIONC2"
# offload S: struct update copy path (`pir_emit_heap_struct_moving`), checked in SSA and output, native == Wasm32 (run_e2e.sh:2-8); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/struct_update_copy/run_e2e.sh" "$PIONC2"
# P103: Wave L0 — nested tuple patterns, Array::is_empty/truncate, Double::is_nan/compare/reinterpret_as_int64 + Hash -0.0, Int::lnot.
# offload S: nested tuple patterns and Double/Float Hash -0.0 normalization, native == Wasm32 (run_e2e.sh:2-6); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/p103_wave_l0_stdlib_tuple/run_e2e.sh" "$PIONC2"
# offload S: LICM alias soundness, native == Wasm32 (run_e2e.sh:1-10); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/p74c_licm_alias_soundness/run_e2e.sh" "$PIONC2"
# `String::split("")` per UTF-8 scalar, malformed bytes as 1-byte parts (dev, --release, ASan, wasm32 node/web/profile).
# offload S: `String::split("")` UTF-8 scalar splitting, native == Wasm32 (run_e2e.sh:2-5); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/str_split_empty_utf8/run_e2e.sh" "$PIONC2"
# Generic arithmetic operator instantiation checks & QBE monomorphization (dev, --release, wasm32, ASan).
# offload S: generic arithmetic monomorphization, native == Wasm32 (run_e2e.sh:1-10); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/generic_arith_mono/run_e2e.sh" "$PIONC2"
# offload S: flat array struct field direct projection, checked in SSA and output, native == Wasm32 (run_e2e.sh:2-6); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/p106_flat_array_field_proj/run_e2e.sh" "$PIONC2"
# P112: native bounded integer string format in hot loops + QBE gcm groupconverts (SSA + Native + Wasm32 + ASan, -d G order, 8 x 625 C reference).
# offload S: bounded format and swtof scheduling, checked in SSA and output, native == Wasm32 (run_e2e.sh:1-10); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/p112_bounded_format_and_swtof_sched/run_e2e.sh" "$PIONC2"
# P99: anonymous struct literals without a struct context fail closed in check (no NULL-struct SIGSEGV); legal contexts Native == Wasm32.
# offload S: anonymous struct literal `pionc check` fail-closed diagnostics and output, native == Wasm32 (run_e2e.sh:2-8)
sh "$ROOT_DIR/tests/e2e/p99_anon_struct_lit/run_e2e.sh" "$PIONC2"
# P109: native 3..8 part concat_n Int / Int64 `.to_string()` stack scratch parts (SSA + Native + Wasm32 + ASan).
# offload S: string concat scratch lowering, checked in SSA and output, native == Wasm32 (run_e2e.sh:1-10); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/p109_concat_scratch/run_e2e.sh" "$PIONC2"
# P30-C: Bugs #16a & #16b (generic higher-order closure return infer + struct method own tparam unification; native + ASan + Wasm32).
# offload S: generic type inference, native == Wasm32 (run_e2e.sh:1-10); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/p30c_generic_infer/run_e2e.sh" "$PIONC2"
# P35-A: second-class `mut` parameters, `mut self`, cross-package (native + ASan/LSan + Wasm32).
# offload S: `mut` parameter semantics, native == Wasm32 (run_e2e.sh:1-10); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/p35a_mut_params/run_e2e.sh" "$PIONC2"
# Round 232: untyped tuple array literal -> generic Array[(K, V)] monomorphization (dev, --release, wasm32, ASan).
# offload S: generic tuple array literal semantics, native == Wasm32 (run_e2e.sh:1-10); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/generic_tuple_array_lit/run_e2e.sh" "$PIONC2"
# P31-C: leading-dot .Variant inference + pure compile-time desugared Pion-JSX + pionc fmt (native + ASan/LSan + Wasm32).
# offload S: leading-dot `.Variant` inference and PIR stats, native == Wasm32 (run_e2e.sh:2-8); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/p31c_jsx_dot/run_e2e.sh" "$PIONC2"
# C-style `for x = init; cond; step` loop-scoped fresh binding (dev, --release, wasm32, ASan).
# offload S: `for` init scoping semantics, native == Wasm32 (run_e2e.sh:1-10); ASan is a by-the-way memory check
sh "$ROOT_DIR/tests/e2e/for_init_scoping/run_e2e.sh" "$PIONC2"
# C of packages under `--profile`: callers behind a C function, a stack that C switches to, and C objects with cache keys of their own.
# offload S: the flags and keys that pionc gives this C and what the report says of incomplete stacks (run_e2e.sh:2-14); how macOS samples and walks such a stack is what runtime/test_prof.c checks above
sh "$ROOT_DIR/tests/e2e/profile_c_stacks/run_e2e.sh" "$PIONC2"
# `async fn` and `.await` (SPEC.md §3.8): programs over waits answered at once, later and mixed, release points of handles, async generics across packages, edits on a used cache.
# offload S: what async code prints, native == Wasm32 (run_e2e.sh:68-77); ASan is a by-the-way memory check (:78-84); a used cache against an empty one is compared as SSA text and output, no native file (:112-117)
sh "$ROOT_DIR/tests/e2e/async_await/run_e2e.sh" "$PIONC2"
E2E
unset PION_OFFLOAD_ONLY
case "$MODE" in
  e2e) ;;
  e2e-offloaded)
    if [ "$(uname -s)" = Darwin ]; then export PION_OFFLOAD_ONLY=1; fi
    cp "$E2E_OFFLOAD" "$E2E_CMDS"
    ;;
  *)
    # Use the full version of each split suite once. Match the command
    # without the split switch or shard mark, keeping PION_SHARD intact.
    # site/run_e2e.sh is not in E2E_OFFLOAD (Chrome layout runs in site.yml),
    # so drop SITE_SKIP_LAYOUT=1 here to run the full site suite locally.
    awk '
      FNR == NR { key = $0; sub(/^PION_(P[0-9]+[A-Z]?|DIAG_DEPS)_ALL=1 /, "", key); full[key] = 1; next }
      {
        line = $0
        sub(/^SITE_SKIP_LAYOUT=1 /, "", line)
        key = line
        sub(/^PION_J1_RC_ONLY=1 /, "", key)
        sub(/[[:space:]]+# shard [0-9]+$/, "", key)
        if (!(key in full)) print line
      }
    ' "$E2E_OFFLOAD" "$E2E_CMDS" > "$RT_LOG_DIR/e2e_local.txt"
    cat "$RT_LOG_DIR/e2e_local.txt" "$E2E_OFFLOAD" > "$E2E_CMDS"
    ;;
esac
E2E_NCR_PREFIX=""
if [ "$(uname -s)" = Darwin ] && [ "${PION_NO_CRASH_REPORT:-}" != 1 ] && [ -x "$OUT_DIR/no-crash-report" ] && "$OUT_DIR/no-crash-report" true; then
  export PION_NO_CRASH_REPORT=1
  E2E_NCR_PREFIX="$OUT_DIR/no-crash-report"
fi
if [ -n "$E2E_SHARD" ]; then
  ${E2E_NCR_PREFIX:+"$E2E_NCR_PREFIX"} sh "$ROOT_DIR/scripts/run-e2e-parallel.sh" --shard "$E2E_SHARD" < "$E2E_CMDS"
else
  ${E2E_NCR_PREFIX:+"$E2E_NCR_PREFIX"} sh "$ROOT_DIR/scripts/run-e2e-parallel.sh" < "$E2E_CMDS"
fi
# P71-C asserts wall-clock HashDoS budgets: run it alone, never next to the pool.
if [ "$MODE" != "e2e-offloaded" ] && { [ -z "$E2E_SHARD" ] || [ "${E2E_SHARD%%/*}" = "0" ]; }; then
  sh "$ROOT_DIR/tests/e2e/p71c_hashdos_bytes/run_e2e.sh" "$PIONC2"
fi

echo "=== ALL 6 VERIFY-ALL GATES PASSED ==="
GATE_ELAPSED_S=$(( $(python3 -S -c 'import time; print(int(time.time()))') - T_GATE_START ))
echo "verify-all.sh total duration: ${GATE_ELAPSED_S}s"
if [ "$GATE_ELAPSED_S" -gt 60 ]; then
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    echo "::warning title=CI duration > 60s::verify-all.sh took ${GATE_ELAPSED_S}s (target <= 60s, hard timeout 300s)"
  fi
  echo "[WARN] verify-all.sh took ${GATE_ELAPSED_S}s (> 60s target)"
fi
