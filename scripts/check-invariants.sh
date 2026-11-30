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
import sys
import tempfile

# Explicitly justified one-time-per-package `impl_keys` traversals.
# Adding any new hot-path linear scan over `impl_keys` MUST be rejected;
# use `tc.impls_by_target` instead.
ALLOWED_IMPL_KEYS_LOOPS = frozenset({
    ("compiler/src/core/qbe.pion", "qbe_collect_ret_default_methods"),
    ("compiler/src/core/sig.pion", "xpkg_sym_has_priv_method"),
})

FN_DECL_RE = re.compile(r"^\s*(?:pub\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)\b")
IMPL_KEYS_LOOP_RE = re.compile(r"\bwhile\b.*\bimpl_keys\.length\(\)")

BANNED_QBE_RE = re.compile(
    r"\b(?:slp_vectorize|auto_vectorize|LLVMCreate|llvm_config|Kvec|Ksimd)\b"
)
BANNED_COMPILER_DEP_RE = re.compile(
    r"\b(?:LLVMCreateBuilder|llvm-config|libLLVM)\b"
)
BANNED_RT_CLI_RE = re.compile(
    r"\b(?:pion_cli_getpid|pion_cli_next_seq|pion_cli_is_windows|pion_cli_sha256_file|pion_fs_lock|pion_fs_trylock|pion_fs_unlock|pion_fs_mkdir_excl)\b"
)

MAX_LIBPIONRT_BYTES = 65536       # AGENTS.md hard gate: < 64 KB
MAX_PIONC_BYTES = 10 * 1024 * 1024  # 10 MB runaway code-bloat ceiling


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
                    if not is_test_file and IMPL_KEYS_LOOP_RE.search(line):
                        if (rel, cur_fn) not in ALLOWED_IMPL_KEYS_LOOPS:
                            errors.append(
                                f"[no-quadratic-scan] unindexed linear scan over `impl_keys` in "
                                f"{rel}:{idx} (fn `{cur_fn}`); index via `tc.impls_by_target` instead"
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

    # 4. Optional built artifact size checks.
    if out_dir:
        rt_lib = os.path.join(out_dir, "libpionrt.a")
        if os.path.isfile(rt_lib):
            sz = os.path.getsize(rt_lib)
            if sz >= MAX_LIBPIONRT_BYTES:
                errors.append(
                    f"[size-budget] {rt_lib} is {sz} bytes (limit < {MAX_LIBPIONRT_BYTES} bytes / 64 KB)"
                )
        for cand in ("pionc", "pionc2", "pionc_stage4"):
            p = os.path.join(out_dir, cand)
            if os.path.isfile(p):
                sz = os.path.getsize(p)
                if sz >= MAX_PIONC_BYTES:
                    errors.append(
                        f"[size-budget] {p} is {sz} bytes (limit < {MAX_PIONC_BYTES} bytes)"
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

        errs = check_repo(tmp, os.path.join(tmp, "out"))
        if errs:
            print("FAIL self-test: clean repo had errors:", errs, file=sys.stderr)
            return 1

        # Case 1: new unindexed impl_keys loop must fail.
        with open(os.path.join(tmp, "compiler", "src", "core", "qbe.pion"), "a") as f:
            f.write("fn bad_lookup(tc : TypeChecker) -> Unit {\n")
            f.write("  while i < tc.impl_keys.length() { i = i + 1 }\n")
            f.write("}\n")
        errs = check_repo(tmp)
        if not any("[no-quadratic-scan]" in e for e in errs):
            print("FAIL self-test: failed to catch unindexed impl_keys loop", file=sys.stderr)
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

    print("[PASS] check-invariants.sh --self-test (clean + 5 violation gates)")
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
