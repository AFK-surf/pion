#!/bin/sh
# Static compiler & constitution invariant linter for AFK-surf/pion.
# Zero external dependencies (POSIX sh + Python 3 standard library).
#
# Usage:
#   sh scripts/check-invariants.sh [--out-dir <dir>] [repo_root]
#   sh scripts/check-invariants.sh --self-test
set -eu

exec python3 - "$@" <<'PYEOF'
from __future__ import annotations
import os
import re
import subprocess
import sys
import tempfile

# Explicitly justified one-time-per-package `.impl_keys` accesses.
# Any new `.impl_keys` read (including aliased `let ks = tc.impl_keys`) in
# `compiler/src/core/` MUST be rejected; index via `tc.impls_by_target` instead.
ALLOWED_IMPL_KEYS_ACCESS = frozenset({
    ("compiler/src/core/types.pion", "import_pkg_into_tc"),
    ("compiler/src/core/types.pion", "tc_register_impl"),
    ("compiler/src/core/qbe.pion", "qbe_collect_ret_default_methods"),
    ("compiler/src/core/sig.pion", "xpkg_sym_has_priv_method"),
})

FN_DECL_RE = re.compile(r"^\s*(?:pub\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)\b")
IMPL_KEYS_ACCESS_RE = re.compile(r"\.impl_keys\b")
PIN_MUT_FIELDS_WRITE_RE = re.compile(r"\.pin_mut_fields\s*=(?!=)")
PIR_SPLIT_UNTYPED_NORM_RE = re.compile(r"\bqbe_needs_untyped_(?:option|result)_norm\b")
ALLOWED_PIN_MUT_FIELDS_WRITE = frozenset({
    ("compiler/src/core/pir_qbe.pion", "pir_emit_expr_borrowed_pin"),
})

BANNED_QBE_RE = re.compile(
    r"\b(?:slp_vectorize|auto_vectorize|LLVMCreate|llvm_config|Kvec|Ksimd)\b"
)
BANNED_COMPILER_DEP_RE = re.compile(
    r"\b(?:LLVMCreateBuilder|llvm-config|libLLVM)\b"
)
BANNED_RT_CLI_RE = re.compile(
    r"\b(?:pion_cli_getpid|pion_cli_next_seq|pion_cli_is_windows|pion_cli_uname_sm|pion_cli_linux_host_arch|pion_cli_sha256_file|pion_fs_lock|pion_fs_trylock|pion_fs_unlock|pion_fs_mkdir_excl)\b"
)

# Build products must never be committed (e.g. the `<name>.obj` that
# `zig cc -target *-windows-* -c x.c -o /dev/null` leaves in the working
# directory). Checked against `git ls-files`, by extension, case-insensitive.
TRACKED_ARTIFACT_RE = re.compile(r"\.(?:obj|o|a|lib|exe|dll|so|dylib|pdb)$", re.IGNORECASE)
# Repository paths allowed to match TRACKED_ARTIFACT_RE anyway (deliberate
# binary fixtures), each with the reason. Empty today.
ALLOWED_TRACKED_ARTIFACTS: dict[str, str] = {}

MAX_LIBPIONRT_BYTES = 65536       # AGENTS.md hard gate: < 64 KB
MAX_PIONC_BYTES = 10 * 1024 * 1024  # 10 MB runaway code-bloat ceiling
MAX_PIR_TOTAL_LOC = 22000         # P5 bounded-retirement ceiling across all non-test pir_*.pion
MAX_PIR_QBE_LOC = 10000           # Single-file pir_qbe.pion ceiling
MAX_QBE_LOC = 25000               # Shared ABI/drop/vtable/driver qbe.pion ceiling (post P5-4B retirement)
MAX_LLBC_LOC = 7300               # Bounded llbc.pion growth during P5 retirement
MAX_LLBC_PIR_MODE = 75            # Bounded pir_mode branches in llbc.pion
MAX_PIREMIT_FIELDS = 41           # Do not grow PirEmit state machine during P5 retirement
MAX_PIR_TREE_FNS = 165            # Bounded LBlock/LStmt/LExpr helper fns across pir_*.pion
PIR_TREE_SIG_RE = re.compile(r"\b(?:LBlock|LStmt|LExpr)\b")


def check_repo(repo_root: str, out_dir: str = "") -> list[str]:
    errors: list[str] = []

    # 1. Pure-Pion compiler source tree: no MoonBit/Rust/LLVM files or refs.
    comp_dir = os.path.join(repo_root, "compiler", "src")
    if os.path.isdir(comp_dir):
        for dirpath, _dirnames, filenames in os.walk(comp_dir):
            for fname in sorted(filenames):
                full = os.path.join(dirpath, fname)
                rel = os.path.relpath(full, repo_root).replace(os.sep, "/")
                if fname.endswith(".mbt") or fname.endswith(".rs") or fname in ("moon.pkg.json", "Cargo.toml"):
                    errors.append(f"[compiler-purity] forbidden non-Pion file in compiler/src: {rel}")
                    continue
                if not fname.endswith(".pion"):
                    continue
                with open(full, "r", encoding="utf-8", errors="replace") as f:
                    lines = f.readlines()
                is_test_file = fname.endswith("_test.pion")
                cur_fn = "<top>"
                for idx, line in enumerate(lines, start=1):
                    m = FN_DECL_RE.match(line)
                    if m:
                        cur_fn = m.group(1)
                    if not is_test_file and BANNED_COMPILER_DEP_RE.search(line):
                        errors.append(f"[no-llvm] banned dependency reference at {rel}:{idx}")
                    stripped_c = line.lstrip()
                    if (
                        not is_test_file
                        and not stripped_c.startswith("//")
                        and IMPL_KEYS_ACCESS_RE.search(line)
                    ):
                        if (rel, cur_fn) not in ALLOWED_IMPL_KEYS_ACCESS:
                            errors.append(
                                f"[no-quadratic-scan] unindexed `.impl_keys` access in "
                                f"{rel}:{idx} (fn `{cur_fn}`); index via `tc.impls_by_target` instead"
                            )
                    if (
                        not is_test_file
                        and not stripped_c.startswith("//")
                        and PIN_MUT_FIELDS_WRITE_RE.search(line)
                    ):
                        if (rel, cur_fn) not in ALLOWED_PIN_MUT_FIELDS_WRITE:
                            errors.append(
                                f"[pir-pin-scope] direct `.pin_mut_fields =` write in "
                                f"{rel}:{idx} (fn `{cur_fn}`); use `pir_emit_expr_borrowed_pin` instead"
                            )
                    if (
                        not is_test_file
                        and not stripped_c.startswith("//")
                        and fname.startswith("pir_")
                        and PIR_SPLIT_UNTYPED_NORM_RE.search(line)
                    ):
                        errors.append(
                            f"[pir-untyped-norm] split untyped norm predicate in "
                            f"{rel}:{idx} (fn `{cur_fn}`); use `qbe_needs_untyped_val_norm` instead"
                        )

    # 2. vendor/qbe constitution guard: no auto-vectorization / wide vector regclass / LLVM.
    qbe_dir = os.path.join(repo_root, "vendor", "qbe")
    if os.path.isdir(qbe_dir):
        for dirpath, _dirnames, filenames in os.walk(qbe_dir):
            for fname in sorted(filenames):
                if not (fname.endswith(".c") or fname.endswith(".h")):
                    continue
                full = os.path.join(dirpath, fname)
                rel = os.path.relpath(full, repo_root).replace(os.sep, "/")
                with open(full, "r", encoding="utf-8", errors="replace") as f:
                    for idx, line in enumerate(f, start=1):
                        if BANNED_QBE_RE.search(line):
                            errors.append(f"[qbe-simplicity] banned backend symbol at {rel}:{idx}: {line.strip()}")

    # 3. Runtime layering guard: compiler-only helpers belong in runtime/pion_cli.c, never pion_rt.c.
    rt_c = os.path.join(repo_root, "runtime", "pion_rt.c")
    if os.path.isfile(rt_c):
        with open(rt_c, "r", encoding="utf-8", errors="replace") as f:
            for idx, line in enumerate(f, start=1):
                stripped = line.lstrip()
                if stripped.startswith("//") or stripped.startswith("/*") or stripped.startswith("*"):
                    continue
                if BANNED_RT_CLI_RE.search(line):
                    errors.append(
                        f"[rt-layering] compiler-only CLI helper leaked into runtime/pion_rt.c:{idx}: {line.strip()}"
                    )

    # 4. Optional built artifact size checks (fail-closed if expected artifacts are missing).
    if out_dir:
        rt_lib = os.path.join(out_dir, "libpionrt.a")
        if not os.path.isfile(rt_lib):
            errors.append(f"[size-budget] required artifact missing: {rt_lib}")
        else:
            sz = os.path.getsize(rt_lib)
            if sz >= MAX_LIBPIONRT_BYTES:
                errors.append(
                    f"[size-budget] {rt_lib} is {sz} bytes (limit < {MAX_LIBPIONRT_BYTES} bytes / 64 KB)"
                )
        found_compiler = False
        for cand in ("pionc", "pionc2", "pionc_linux", "pionc_stage4"):
            p = os.path.join(out_dir, cand)
            if os.path.isfile(p):
                found_compiler = True
                sz = os.path.getsize(p)
                if sz >= MAX_PIONC_BYTES:
                    errors.append(
                        f"[size-budget] {p} is {sz} bytes (limit < {MAX_PIONC_BYTES} bytes)"
                    )
        if not found_compiler:
            errors.append(
                f"[size-budget] no compiler binary found in {out_dir} "
                f"(expected one of pionc, pionc2, pionc_linux, pionc_stage4)"
            )

    # 5. `pionc docs` index (SPEC.md §5.11) in sync with its sources, within its size cap.
    gen = os.path.join(repo_root, "scripts", "gen-docs-index.py")
    if os.path.isfile(gen):
        import subprocess
        r = subprocess.run([sys.executable, gen, "--check"], capture_output=True, text=True)
        if r.returncode != 0:
            errors.append("[docs-index] " + (r.stderr.strip() or r.stdout.strip()))

    # 6. P5 bounded-retirement PIR budget guardrails (prevent PIR from growing into a second qbe.pion).
    core_dir = os.path.join(repo_root, "compiler", "src", "core")
    if os.path.isdir(core_dir):
        pir_total_loc = 0
        pir_tree_fns = 0
        for fname in sorted(os.listdir(core_dir)):
            if fname.startswith("pir_") and fname.endswith(".pion") and not fname.endswith("_test.pion"):
                p = os.path.join(core_dir, fname)
                with open(p, "r", encoding="utf-8", errors="replace") as f:
                    pir_lines = f.readlines()
                n_loc = len(pir_lines)
                pir_total_loc += n_loc
                li = 0
                while li < n_loc:
                    if FN_DECL_RE.match(pir_lines[li]):
                        sig = pir_lines[li]
                        lj = li + 1
                        while lj < n_loc and "{" not in sig:
                            sig += pir_lines[lj]
                            lj += 1
                        if PIR_TREE_SIG_RE.search(sig):
                            pir_tree_fns += 1
                    li += 1
                if fname == "pir_qbe.pion" and n_loc >= MAX_PIR_QBE_LOC:
                    errors.append(
                        f"[pir-budget] compiler/src/core/pir_qbe.pion is {n_loc} LOC (limit < {MAX_PIR_QBE_LOC})"
                    )
        if pir_total_loc > MAX_PIR_TOTAL_LOC:
            errors.append(
                f"[pir-budget] total non-test pir_*.pion LOC is {pir_total_loc} (limit <= {MAX_PIR_TOTAL_LOC})"
            )
        if pir_tree_fns > MAX_PIR_TREE_FNS:
            errors.append(
                f"[pir-budget] LBlock/LStmt/LExpr fns in pir_*.pion is {pir_tree_fns} (limit <= {MAX_PIR_TREE_FNS})"
            )
        pir_qbe_p = os.path.join(core_dir, "pir_qbe.pion")
        if os.path.isfile(pir_qbe_p):
            in_pe = False
            pe_fields = 0
            with open(pir_qbe_p, "r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    if not in_pe:
                        if line.startswith("struct PirEmit {"):
                            in_pe = True
                    else:
                        if line.startswith("}"):
                            break
                        if ":" in line and not line.lstrip().startswith("//"):
                            pe_fields += 1
            if pe_fields > MAX_PIREMIT_FIELDS:
                errors.append(
                    f"[pir-budget] struct PirEmit has {pe_fields} fields (limit <= {MAX_PIREMIT_FIELDS})"
                )
        llbc_p = os.path.join(core_dir, "llbc.pion")
        if os.path.isfile(llbc_p):
            llbc_loc = 0
            pir_mode_cnt = 0
            with open(llbc_p, "r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    llbc_loc += 1
                    if "pir_mode" in line:
                        pir_mode_cnt += 1
            if llbc_loc > MAX_LLBC_LOC:
                errors.append(
                    f"[pir-budget] compiler/src/core/llbc.pion is {llbc_loc} LOC (limit <= {MAX_LLBC_LOC})"
                )
            if pir_mode_cnt > MAX_LLBC_PIR_MODE:
                errors.append(
                    f"[pir-budget] compiler/src/core/llbc.pion has {pir_mode_cnt} pir_mode refs (limit <= {MAX_LLBC_PIR_MODE})"
                )
        qbe_p = os.path.join(core_dir, "qbe.pion")
        if os.path.isfile(qbe_p):
            with open(qbe_p, "r", encoding="utf-8", errors="replace") as f:
                qbe_loc = sum(1 for _ in f)
            if qbe_loc > MAX_QBE_LOC:
                errors.append(
                    f"[qbe-budget] compiler/src/core/qbe.pion is {qbe_loc} LOC (limit <= {MAX_QBE_LOC})"
                )

    # 7. No committed build products (`git ls-files`; skipped outside a git checkout).
    import subprocess as git_sp
    try:
        r = git_sp.run(["git", "-C", repo_root, "ls-files", "-z"], capture_output=True)
    except OSError:
        r = None
    if r is not None and r.returncode == 0:
        for rel in r.stdout.decode("utf-8", errors="replace").split("\0"):
            if rel and TRACKED_ARTIFACT_RE.search(rel) and rel not in ALLOWED_TRACKED_ARTIFACTS:
                errors.append(
                    f"[tracked-artifact] build product committed: {rel} "
                    "(git rm --cached it; a deliberate fixture goes in ALLOWED_TRACKED_ARTIFACTS with its reason)"
                )

    return errors


def run_self_test() -> int:
    with tempfile.TemporaryDirectory(prefix="pion-inv-selftest-") as tmp:
        # Clean synthetic repo must pass.
        os.makedirs(os.path.join(tmp, "compiler", "src", "core"), exist_ok=True)
        os.makedirs(os.path.join(tmp, "vendor", "qbe"), exist_ok=True)
        os.makedirs(os.path.join(tmp, "runtime"), exist_ok=True)
        os.makedirs(os.path.join(tmp, "out"), exist_ok=True)

        with open(os.path.join(tmp, "compiler", "src", "core", "qbe.pion"), "w") as f:
            f.write("fn qbe_collect_ret_default_methods(tc : TypeChecker) -> Unit {\n")
            f.write("  while i < tc.impl_keys.length() { i = i + 1 }\n")
            f.write("}\n")
        with open(os.path.join(tmp, "vendor", "qbe", "rega.c"), "w") as f:
            f.write("int rega_ok(void) { return 0; }\n")
        with open(os.path.join(tmp, "runtime", "pion_rt.c"), "w") as f:
            f.write("int pion_rt_ok(void) { return 0; }\n")
        with open(os.path.join(tmp, "out", "libpionrt.a"), "wb") as f:
            f.write(b"\0" * 50000)
        with open(os.path.join(tmp, "out", "pionc_linux"), "wb") as f:
            f.write(b"\0" * 100000)

        errs = check_repo(tmp, os.path.join(tmp, "out"))
        if errs:
            print("FAIL self-test: clean repo had errors:", errs, file=sys.stderr)
            return 1

        # Case 1: aliased `.impl_keys` access outside allowlist must fail.
        with open(os.path.join(tmp, "compiler", "src", "core", "qbe.pion"), "a") as f:
            f.write("fn bad_lookup(tc : TypeChecker) -> Unit {\n")
            f.write("  let ks = tc.impl_keys\n")
            f.write("}\n")
        errs = check_repo(tmp)
        if not any("[no-quadratic-scan]" in e for e in errs):
            print("FAIL self-test: failed to catch aliased .impl_keys access", file=sys.stderr)
            return 1

        # Case 2: banned QBE auto-vectorization symbol must fail.
        with open(os.path.join(tmp, "vendor", "qbe", "rega.c"), "a") as f:
            f.write("int slp_vectorize(void) { return 1; }\n")
        errs = check_repo(tmp)
        if not any("[qbe-simplicity]" in e for e in errs):
            print("FAIL self-test: failed to catch banned QBE symbol", file=sys.stderr)
            return 1

        # Case 3: CLI helper leaked into pion_rt.c must fail.
        with open(os.path.join(tmp, "runtime", "pion_rt.c"), "a") as f:
            f.write("long x = pion_cli_getpid();\n")
        errs = check_repo(tmp)
        if not any("[rt-layering]" in e for e in errs):
            print("FAIL self-test: failed to catch runtime layering leak", file=sys.stderr)
            return 1

        # Case 4: non-Pion file in compiler/src must fail.
        with open(os.path.join(tmp, "compiler", "src", "core", "bad.mbt"), "w") as f:
            f.write("// forbidden\n")
        errs = check_repo(tmp)
        if not any("[compiler-purity]" in e for e in errs):
            print("FAIL self-test: failed to catch .mbt in compiler/src", file=sys.stderr)
            return 1

        # Case 5: oversized libpionrt.a must fail.
        with open(os.path.join(tmp, "out", "libpionrt.a"), "wb") as f:
            f.write(b"\0" * 66000)
        errs = check_repo(tmp, os.path.join(tmp, "out"))
        if not any("[size-budget]" in e for e in errs):
            print("FAIL self-test: failed to catch oversized libpionrt.a", file=sys.stderr)
            return 1

        # Case 6: missing compiler binary in --out-dir must fail closed.
        os.unlink(os.path.join(tmp, "out", "pionc_linux"))
        errs = check_repo(tmp, os.path.join(tmp, "out"))
        if not any("no compiler binary found" in e for e in errs):
            print("FAIL self-test: failed to catch missing compiler binary", file=sys.stderr)
            return 1

        # Case 7: LBlock/LStmt/LExpr fn count boundary in pir_*.pion (165 pass, 166 fail).
        pir_test_f = os.path.join(tmp, "compiler", "src", "core", "pir_synth.pion")
        with open(pir_test_f, "w") as f:
            for k in range(MAX_PIR_TREE_FNS):
                f.write(f"fn pir_s_{k}(b : LBlock) -> LBlock {{ b }}\n")
        errs = check_repo(tmp)
        if any("LBlock/LStmt/LExpr fns" in e for e in errs):
            print("FAIL self-test: rejected exact 165 LBlock fns", file=sys.stderr)
            return 1
        with open(pir_test_f, "a") as f:
            f.write("fn pir_s_overflow(b : LBlock) -> LBlock { b }\n")
        errs = check_repo(tmp)
        if not any("LBlock/LStmt/LExpr fns" in e for e in errs):
            print("FAIL self-test: failed to catch 166 LBlock fns", file=sys.stderr)
            return 1

        # Case 8: qbe.pion LOC ceiling (MAX_QBE_LOC pass, MAX_QBE_LOC + 1 fail).
        qbe_test_f = os.path.join(tmp, "compiler", "src", "core", "qbe.pion")
        with open(qbe_test_f, "w") as f:
            f.write("\n" * (MAX_QBE_LOC + 1))
        errs = check_repo(tmp)
        if not any("qbe.pion is" in e for e in errs):
            print("FAIL self-test: failed to catch qbe.pion LOC overflow", file=sys.stderr)
            return 1

        # Case 9: direct `.pin_mut_fields =` write outside pir_emit_expr_borrowed_pin must fail.
        with open(os.path.join(tmp, "compiler", "src", "core", "pir_bad_pin.pion"), "w") as f:
            f.write("fn bad_pin(pe : PirEmit) -> Unit {\n  pe.pin_mut_fields = true\n}\n")
        errs = check_repo(tmp)
        if not any("[pir-pin-scope]" in e for e in errs):
            print("FAIL self-test: failed to catch direct .pin_mut_fields write", file=sys.stderr)
            return 1

        # Case 10: split qbe_needs_untyped_{option,result}_norm in pir_*.pion must fail.
        with open(os.path.join(tmp, "compiler", "src", "core", "pir_bad_norm.pion"), "w") as f:
            f.write("fn bad_norm(g : QbeGen, a : Ty, b : Ty) -> Bool {\n  qbe_needs_untyped_option_norm(g, a, b)\n}\n")
        errs = check_repo(tmp)
        if not any("[pir-untyped-norm]" in e for e in errs):
            print("FAIL self-test: failed to catch split untyped norm predicate in pir_*.pion", file=sys.stderr)
            return 1

        # Case 11: a committed build product must fail; an allowlisted one must not.
        try:
            subprocess.run(["git", "init", "-q", tmp], check=True, capture_output=True)
            with open(os.path.join(tmp, "proc_win.obj"), "wb") as f:
                f.write(b"\0")
            subprocess.run(["git", "-C", tmp, "add", "proc_win.obj"], check=True, capture_output=True)
        except (OSError, subprocess.CalledProcessError) as e:
            print(f"FAIL self-test: could not set up a git repo for the artifact gate: {e}", file=sys.stderr)
            return 1
        errs = check_repo(tmp)
        if not any("[tracked-artifact] build product committed: proc_win.obj" in e for e in errs):
            print("FAIL self-test: failed to catch a committed .obj", file=sys.stderr)
            return 1
        ALLOWED_TRACKED_ARTIFACTS["proc_win.obj"] = "self-test fixture"
        try:
            errs = check_repo(tmp)
        finally:
            del ALLOWED_TRACKED_ARTIFACTS["proc_win.obj"]
        if any("[tracked-artifact]" in e for e in errs):
            print("FAIL self-test: rejected an allowlisted artifact", file=sys.stderr)
            return 1

    print("[PASS] check-invariants.sh --self-test (clean + 11 violation gates)")
    return 0


def main(argv: list[str]) -> int:
    out_dir = ""
    repo_root = ""
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--self-test":
            return run_self_test()
        if a == "--out-dir":
            if i + 1 >= len(argv):
                print("usage: check-invariants.sh [--out-dir <dir>] [repo_root]", file=sys.stderr)
                return 2
            out_dir = argv[i + 1]
            i += 2
            continue
        if a.startswith("--"):
            print(f"unknown option: {a}", file=sys.stderr)
            return 2
        repo_root = a
        i += 1
    if not repo_root:
        repo_root = os.getcwd()
    errs = check_repo(repo_root, out_dir)
    if errs:
        for e in errs:
            print(f"INVARIANT VIOLATION: {e}", file=sys.stderr)
        return 1
    print(f"[PASS] check-invariants.sh ({repo_root})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
PYEOF
