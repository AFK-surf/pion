#!/bin/sh
# Static compiler & constitution invariant linter for AFK-surf/pion.
# Zero external dependencies (POSIX sh + Python 3 standard library).
#
# Usage:
#   sh scripts/check-invariants.sh [--out-dir <dir>] [repo_root]
#   sh scripts/check-invariants.sh --self-test
set -eu

exec python3 -S - "$@" <<'PYEOF'
from __future__ import annotations
import os
from fnmatch import fnmatchcase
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
BANNED_LEAN_GLOBAL_IOREF_RE = re.compile(r"\binitialize\b.*\bIO\.Ref\b")

# Build products must never be committed (e.g. the `<name>.obj` that
# `zig cc -target *-windows-* -c x.c -o /dev/null` leaves in the working
# directory). Checked against `git ls-files`, by extension, case-insensitive.
TRACKED_ARTIFACT_RE = re.compile(r"\.(?:obj|o|a|lib|exe|dll|so|dylib|pdb)$", re.IGNORECASE)
# Repository paths allowed to match TRACKED_ARTIFACT_RE anyway (deliberate
# binary fixtures), each with the reason. Empty today.
ALLOWED_TRACKED_ARTIFACTS: dict[str, str] = {}

# 10 MB runaway code-bloat ceiling. It gates the self-hosted compiler CI bootstraps (a dev build);
# the packaged `--release` pionc is larger and only reported, against the same figure, by
# PIONC_SIZE_LIMIT in scripts/build-pionc-release.sh: change both together.
MAX_PIONC_BYTES = 10 * 1024 * 1024
LOW_PIONC_HEADROOM_WARN = 1024 * 1024  # Non-fatal [WARN] when a compiler binary has headroom < 1 MiB
ORPHAN_E2E_SCRIPTS = (
    "scripts/test-linux.sh",
    "scripts/verify-all.sh",
    "scripts/test-windows.sh",
    "scripts/test-qbe-gate.sh",
)


def check_orphan_e2e(repo_root: str) -> list[str]:
    """Every tests/e2e/<name>/run_e2e.sh must be referenced (outside `#` comments)
    by at least one CI entry script or workflow file."""
    e2e_root = os.path.join(repo_root, "tests", "e2e")
    if not os.path.isdir(e2e_root):
        return []
    entries: list[str] = []
    for rel in ORPHAN_E2E_SCRIPTS:
        p = os.path.join(repo_root, rel)
        if os.path.isfile(p):
            with open(p, "r", encoding="utf-8", errors="replace") as f:
                entries.append("\n".join(l for l in f if not l.lstrip().startswith("#")))
    wf_dir = os.path.join(repo_root, ".github", "workflows")
    if os.path.isdir(wf_dir):
        for fname in sorted(os.listdir(wf_dir)):
            if fname.endswith((".yml", ".yaml")):
                p = os.path.join(wf_dir, fname)
                if os.path.isfile(p):
                    with open(p, "r", encoding="utf-8", errors="replace") as f:
                        entries.append("\n".join(l for l in f if not l.lstrip().startswith("#")))
    errors: list[str] = []
    for name in sorted(os.listdir(e2e_root)):
        runner = os.path.join(e2e_root, name, "run_e2e.sh")
        if not os.path.isfile(runner):
            continue
        pat = re.compile(rf"tests[/\\]e2e[/\\]{re.escape(name)}[/\\]run_e2e\.sh(?![A-Za-z0-9_.-])")
        if not any(pat.search(txt) for txt in entries):
            errors.append(
                f"[orphan-e2e] tests/e2e/{name}/run_e2e.sh is not referenced by any CI entry script "
                f"({', '.join(ORPHAN_E2E_SCRIPTS)}) or .github/workflows/*.yml"
            )
    return errors
# Match within one directory so splits stay charged to their family.
HOTSPOT_LIMITS = {
    "cli/diag_native.pion": 2050,
    "cli/elf_link.pion": 1100,
    "cli/libsystem_stub.pion": 350,
    "cli/native_link*.pion": 9654,
    "cli/pkg_check_drv.pion": 360,
    "cli/pkg_pack.pion": 380,
    "cli/pkg_rec.pion": 290,
    "cli/test_grouped.pion": 460,
    "cli/test_split.pion": 255,
    "cli/unit_recs.pion": 300,
    "cli/ws_dag*.pion": 8210,
    "cli/ws_load*.pion": 10950,
    "cli/xz.pion": 760,
    "core/agg_fresh*.pion": 920,
    "core/arr_fastpath.pion": 540,
    "core/async*.pion": 2350,
    "core/body_skip.pion": 350,
    "core/borrow*.pion": 4750,
    "core/builtin_attrs.pion": 220,
    "core/call_unique.pion": 2400,
    "core/fn_facts*.pion": 820,
    "core/init_*.pion": 3500,
    "core/lean_sem.pion": 3200,
    "core/lean_sem_split.pion": 320,
    "core/lean_sem_types.pion": 900,
    "core/lint.pion": 6255,
    "core/lint_idioms.pion": 2800,
    "core/lint_structure.pion": 500,
    "core/mg_edges.pion": 230,
    "core/mut_global*.pion": 6400,
    "core/name_hint.pion": 260,
    "core/owner_names.pion": 280,
    "core/pkg_asks.pion": 540,
    "core/pkg_check.pion": 220,
    "core/pkg_groups.pion": 660,
    "core/pkg_keys.pion": 260,
    "core/pkg_slices.pion": 340,
    "core/profile.pion": 4300,
    "core/region_repeat.pion": 350,
    "core/region*.pion": 1500,
    "core/sig_p2.pion": 7500,
    "core/sig_p3.pion": 520,
    "core/sig*.pion": 9150,
    "core/simd_blocks.pion": 620,
    "core/stub_keep.pion": 340,
    "core/trait_pick.pion": 290,
    "core/types*.pion": 50000,
    "core/ty_summary.pion": 970,
    "core/wasm_simd_blocks.pion": 1220,
    "core/weak*.pion": 3400,
}

# Frozen allowlist of historical non-test compiler/src/{core,cli}/*.pion files
# already > MAX_UNGATED_NEW_FILE_LOC without an explicit LOC budget rule above
# (or pir_*/qbe*/llbc.pion/borrow_cert_bridge.pion). Any new or newly split file
# exceeding MAX_UNGATED_NEW_FILE_LOC must be registered in HOTSPOT_LIMITS instead.
MAX_UNGATED_NEW_FILE_LOC = 200
# Aggregate ceilings for unregistered non-test compiler/src/{core,cli}/*.pion
# micro-files (<= MAX_UNGATED_NEW_FILE_LOC and not in LEGACY_UNGATED_PION_FILES).
MAX_UNGATED_MICRO_FILES = 53
MAX_UNGATED_MICRO_LOC = 8700
LEGACY_UNGATED_PION_FILES = frozenset({
    "cli/cache_bench_cmd.pion",
    "cli/cross.pion",
    "cli/cstub_scan.pion",
    "cli/diag_compile.pion",
    "cli/diag_deps.pion",
    "cli/diag_wasm.pion",
    "cli/docs.pion",
    "cli/docs_index.pion",
    "cli/embed_drv.pion",
    "cli/install.pion",
    "cli/link_line.pion",
    "cli/main.pion",
    "cli/prebuilt.pion",
    "cli/provenance_drv.pion",
    "cli/reach_drv.pion",
    "cli/remote_cas.pion",
    "cli/test_cmd.pion",
    "cli/test_events.pion",
    "cli/tools_cmd.pion",
    "cli/unit_build.pion",
    "cli/unlisted.pion",
    "core/ast.pion",
    "core/audit.pion",
    "core/cas.pion",
    "core/closure_analysis.pion",
    "core/demangle.pion",
    "core/derive.pion",
    "core/diag.pion",
    "core/embed.pion",
    "core/fmt.pion",
    "core/inline_rc.pion",
    "core/inline_rc_tv.pion",
    "core/lean.pion",
    "core/lexer.pion",
    "core/lint_antifootgun.pion",
    "core/lint_mutex.pion",
    "core/lint_purity.pion",
    "core/manifest.pion",
    "core/mutex_fix.pion",
    "core/parser.pion",
    "core/provenance.pion",
    "core/query.pion",
    "core/query_types.pion",
    "core/reach.pion",
    "core/reexport.pion",
    "core/remote_cas_proto.pion",
    "core/scope_escape.pion",
    "core/simd_bytes.pion",
    "core/simd_crc32.pion",
    "core/simd_f32.pion",
    "core/simd_rgba8.pion",
    "core/simd_strip.pion",
    "core/sort_int.pion",
    "core/ssa_dedup.pion",
    "core/stub_pos.pion",
    "core/symtab.pion",
    "core/wasm.pion",
    "core/wasm_p2.pion",
    "core/wasm_p3.pion",
    "core/wasm_rt_ssa.pion",
    "core/wasm_simd.pion",
})

MAX_TLS_MACOS_LOC = 4400          # Bounded std/tls/csrc/tls_macos.c LOC ceiling

MAX_PIR_TOTAL_LOC = 21300         # P5 bounded-retirement ceiling across all non-test pir_*.pion
MAX_BORROW_CERT_BRIDGE_LOC = 1100  # borrow_cert_bridge.pion stays a pure PIR -> certificate projection (no emitters)
BORROW_CERT_BRIDGE_EMIT_FN_RE = re.compile(r"\b(?:pub\s+)?fn(?:\s*\[[^\]]*\])?\s+(?:[A-Za-z0-9_]+::)*\w*emit\w*\b")
BORROW_CERT_BRIDGE_EMIT_CALL_RE = re.compile(r"\b(?:qbe_emit\w*|pir_(?:try_)?emit\w*)\s*\(")
BORROW_CERT_BRIDGE_FEFF_RE = re.compile(r"\b(?:pir_fn_no_arr_mut_vis|pir_loop_citem_ro|no_arr_mut_cache)\b|\bsig_feff_")
MAX_PIR_QBE_LOC = 10000           # Single-file pir_qbe.pion ceiling
MAX_QBE_LOC = 25000               # Shared ABI/drop/vtable/driver qbe.pion ceiling, summed over QBE_LEGACY_FILE_RE (post P5-4B retirement)
QBE_LEGACY_FILE_RE = re.compile(r"^qbe(?:_p[0-9]+)?\.pion$")  # qbe.pion and the parts split out of it
MAX_ALL_QBE_LOC = 29100           # Every non-test qbe*.pion summed, so code moved out of qbe.pion into qbe_mono.pion / qbe_*.pion stays budgeted
MAX_LINT_FAMILY_LOC = 14100       # Non-test core/{lint*.pion,strong_temp.pion,mutex_fix.pion,trait_call_fix.pion} total LOC ratchet (prevents <200-LOC splits)
LINT_FAMILY_EXACT = frozenset({"strong_temp.pion", "mutex_fix.pion", "trait_call_fix.pion"})
MAX_QBE_TOTAL_LOC = 43200         # Bounded vendor/qbe/**/*.{c,h} total LOC ceiling
MAX_QBE_SPILL_LOC = 2600          # Bounded vendor/qbe/spill.c LOC ceiling (post-rega passes live in postopt.c)
MAX_QBE_POSTOPT_LOC = 4000        # Bounded vendor/qbe/postopt.c LOC ceiling, so spill.c code cannot simply move here
MAX_LLBC_LOC = 7300               # Bounded llbc.pion growth during P5 retirement
MAX_LLBC_PIR_MODE = 75            # Bounded pir_mode branches in llbc.pion
MAX_PIREMIT_FIELDS = 39           # Do not grow PirEmit state machine during P5 retirement
MAX_PIR_TREE_FNS = 148            # Bounded LBlock/LStmt/LExpr helper fns across pir_*.pion
PIR_TREE_SIG_RE = re.compile(r"\b(?:LBlock|LStmt|LExpr)\b")
MAX_PION_BUILTIN_LIT_LINES = 531  # Ratchet for non-test compiler/src/**/*.pion lines with "Pion.*" literals (<= 1000)
MAX_PION_BUILTIN_LIT_COUNT = 770  # Ratchet for total "Pion.*" string literal occurrences (monotonic decrease)
PION_BUILTIN_LIT_RE = re.compile(r'"Pion\.[^"]*"')
LOW_HEADROOM_WARN = 250           # Non-fatal [WARN] when any tracked LOC budget has headroom < 250


def _check_loc_budget(
    label: str,
    val: int,
    limit: int,
    err_msg: str,
    errors: list[str],
    warnings: list[str],
    strict_lt: bool = False,
    low_headroom: int = LOW_HEADROOM_WARN,
) -> None:
    if (val >= limit) if strict_lt else (val > limit):
        errors.append(err_msg)
    elif limit - val < low_headroom:
        warnings.append(f"{label} headroom < {low_headroom} ({val} / {limit}, headroom={limit - val})")


CLI_SIG_WRITE_RE = re.compile(r"drv_write_cas_text_atomic\(\s*world\s*,\s*[A-Za-z_.]*(sig|stub)_path\b")
CLI_RAW_TC_RE = re.compile(r"\b(check_source_files\w*|check_package\w*|check_parsed_files\w*|cli_prepare_qbe_units\w*|cli_compile_qbe_entry\w*)\s*\(")
CLI_TC_WRAPPERS = ("drv_tc", "drv_tc_types", "drv_tc_units", "drv_tc_entry")
CLI_EMBED_READ_OK = {"drv_embed_read_emb", "drv_server_embed_env", "drv_embed_env_pkg_dir", "drv_embed_read_opened"}


def _pion_code_only(text: str) -> str:
    """`text` with string literal contents and `//` comments blanked (same
    length, newlines kept), so brackets and names are only code."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if c == "#" and i + 1 < n and text[i + 1] == "|":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if c == '"':
            out.append('"')
            i += 1
            while i < n and text[i] != '"':
                if text[i] == "\\" and i + 1 < n:
                    out.append("  ")
                    i += 2
                    continue
                out.append("\n" if text[i] == "\n" else " ")
                i += 1
            if i < n:
                out.append('"')
                i += 1
            continue
        if c == "'" and i + 2 < n and (text[i + 2] == "'" or (text[i + 1] == "\\" and i + 3 < n and text[i + 3] == "'")):
            k = i + (4 if text[i + 1] == "\\" else 3)
            out.append(" " * (k - i))
            i = k
            continue
        out.append(c)
        i += 1
    return "".join(out)


def _strip_pion_comments(text: str) -> str:
    """`text` with `//` and `#|` comments blanked, keeping string literal contents and newlines."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if c == "#" and i + 1 < n and text[i + 1] == "|":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if c == '"':
            out.append('"')
            i += 1
            while i < n and text[i] != '"':
                if text[i] == "\\" and i + 1 < n:
                    out.append(text[i : i + 2])
                    i += 2
                    continue
                out.append(text[i])
                i += 1
            if i < n:
                out.append('"')
                i += 1
            continue
        if c == "'" and i + 2 < n and (text[i + 2] == "'" or (text[i + 1] == "\\" and i + 3 < n and text[i + 3] == "'")):
            k = i + (4 if text[i + 1] == "\\" else 3)
            out.append(" " * (k - i))
            i = k
            continue
        out.append(c)
        i += 1
    return "".join(out)


def check_pion_builtin_lits(
    files: dict[str, str],
    max_lines: int = MAX_PION_BUILTIN_LIT_LINES,
    max_count: int = MAX_PION_BUILTIN_LIT_COUNT,
) -> list[str]:
    """Ratchet `"Pion.*"` string literals across non-test compiler/src/**/*.pion files
    and forbid duplicate `"Pion.*"` literals in core/builtin_attrs.pion."""
    errs: list[str] = []
    lit_lines = 0
    lit_count = 0
    for rel, text in sorted(files.items()):
        if not rel.endswith(".pion") or rel.endswith("_test.pion"):
            continue
        seen_ba: set[str] = set()
        for idx, line in enumerate(_strip_pion_comments(text).split("\n"), start=1):
            hits = PION_BUILTIN_LIT_RE.findall(line)
            if hits:
                lit_lines += 1
                lit_count += len(hits)
                if rel == "core/builtin_attrs.pion":
                    for h in hits:
                        if h in seen_ba:
                            errs.append(f"[builtin-attrs-dup] compiler/src/{rel}:{idx}: duplicate literal {h}")
                        seen_ba.add(h)
    if lit_lines > max_lines:
        errs.append(
            f"[pion-builtin-lits] non-test compiler/src/**/*.pion lines with \"Pion.*\" literals "
            f"is {lit_lines} (limit <= {max_lines}); reuse core/builtin_attrs.pion"
        )
    if lit_count > max_count:
        errs.append(
            f"[pion-builtin-lits] non-test compiler/src/**/*.pion \"Pion.*\" literal count "
            f"is {lit_count} (limit <= {max_count}); reuse core/builtin_attrs.pion"
        )
    return errs


def pion_builtin_lits_self_test() -> list[str]:
    errs: list[str] = []
    base = {
        "core/a.pion": 'let x = "Pion.A.x"\nlet y = "Pion.B.y" + "Pion.C.z"\n// "Pion.Comment.ignored"\n',
        "core/a_test.pion": 'let t = "Pion.Test.ignored"\n',
        "core/builtin_attrs.pion": 'let p = "Pion."\n',
    }
    if check_pion_builtin_lits(base, max_lines=3, max_count=4):
        errs.append("pion builtin lits self-test: rejected exact boundary (3 lines, 4 literals)")
    if not any("lines with" in e for e in check_pion_builtin_lits(base, max_lines=2, max_count=4)):
        errs.append("pion builtin lits self-test: failed to catch line-count overflow")
    if not any("literal count" in e for e in check_pion_builtin_lits(base, max_lines=3, max_count=3)):
        errs.append("pion builtin lits self-test: failed to catch literal-count overflow")
    dup = dict(base, **{"core/builtin_attrs.pion": 'let a = "Pion.X.y"\nlet b = "Pion.X.y"\n'})
    if not any("[builtin-attrs-dup]" in e for e in check_pion_builtin_lits(dup, max_lines=10, max_count=10)):
        errs.append("pion builtin lits self-test: failed to catch duplicate literal in builtin_attrs.pion")
    return errs


def _fn_spans(code: str) -> list:
    """(name, start, end) of each top-level `fn`."""
    starts = [(m.group(1), m.start()) for m in re.finditer(r"^(?:pub )?(?:unsafe )?fn ([A-Za-z0-9_]+)", code, re.M)]
    spans = []
    for k, (nm, st) in enumerate(starts):
        en = starts[k + 1][1] if k + 1 < len(starts) else len(code)
        spans.append((nm, st, en))
    return spans


def _fn_at(spans: list, pos: int) -> str:
    for nm, st, en in spans:
        if st <= pos < en:
            return nm
    return ""


# Only the owning mutator can keep the map and its insertion-order index in sync.
INDEXED_TABLES = {
    "eq_tparams": "eq_keys",
    "op_tparams": "op_keys",
    "map_key_obligations": "map_key_ob_keys",
    "eq_trait_obligations": "eq_trait_ob_keys",
}
INDEX_WRITES = re.compile(
    r"\.\s*(?:(?P<table>" + "|".join(INDEXED_TABLES) + r")\s*\.\s*set"
    r"|(?P<keys>" + "|".join(INDEXED_TABLES.values()) + r")\s*\.\s*push)\s*\("
)


def check_index_writes(fname: str, text: str) -> list:
    if fname.endswith("_test.pion") or not INDEX_WRITES.search(text):
        return []
    code = _pion_code_only(text)
    spans = _fn_spans(code)
    errors = []
    for m in INDEX_WRITES.finditer(code):
        table = m["table"] or next(t for t, k in INDEXED_TABLES.items() if k == m["keys"])
        owner = table + "_add"
        if fname != "types.pion" or _fn_at(spans, m.start()) != owner:
            line = code.count("\n", 0, m.start()) + 1
            errors.append(f"[indexed-write] compiler/src/core/{fname}:{line}: use {owner}")
    return errors


# `irc_release_pass1` expands `pion_rc_slot_set` sites under fixed `_ss_` names without
# looking for a clash. Its input is only ever SSA this compiler's own emitter wrote, so it
# is enough that no emitter writes such a temporary or label.
SS_NAME_RE = re.compile(r'[%@"]_ss_')


def check_ss_names(rel: str, text: str) -> list:
    if rel.endswith(("_test.pion", "core/inline_rc.pion")):
        return []
    return [
        f"[ss-names] {rel}:{i}: `_ss_` temporaries and labels belong to inline_rc.pion"
        for i, line in enumerate(text.split("\n"), start=1)
        if SS_NAME_RE.search(line) and not line.lstrip().startswith("//")
    ]


def ss_names_self_test() -> list:
    errors = []
    for rel, text, n in [
        ("compiler/src/core/a.pion", 'qbe_emit(g, "%_ss_p =l add ")\n  qbe_lbl(g, "_ss_do")\n"@_ss_x"', 3),
        ("compiler/src/core/a.pion", '// `%_ss_p`\n"%_miss_"', 0),
        ("compiler/src/core/inline_rc.pion", '"%_ss_p"', 0),
        ("compiler/src/core/a_test.pion", '"%_ss_p"', 0),
    ]:
        if len(check_ss_names(rel, text)) != n:
            errors.append(f"ss names: expected {n} violations in {rel}: {text!r}")
    return errors


def index_writes_self_test() -> list:
    errors = []
    for table, keys in INDEXED_TABLES.items():
        body = f"tc.{table}.set(k, v)\n  tc.{keys}\n    .push(k)"
        good = f"fn {table}_add() {{ {body} }}\n"
        bad = f"fn other() {{ {body} }}\n"
        if check_index_writes("types.pion", good) or check_index_writes("types_test.pion", bad):
            errors.append(f"indexed writes: rejected owner or test for {table}")
        if check_index_writes("other.pion", f'// tc.{table}.set(k,v)\n"tc.{keys}.push(k)"'):
            errors.append(f"indexed writes: flagged comment or literal for {table}")
        for fname, text in [("types.pion", good + bad), ("other.pion", good)]:
            if len(check_index_writes(fname, text)) != 2:
                errors.append(f"indexed writes: missed direct write for {table} in {fname}")
    return errors


def _inside_tc_wrapper(code: str, pos: int) -> bool:
    """Whether `pos` lies in a closure passed directly to one of
    CLI_TC_WRAPPERS: the innermost enclosing `fn(...) {` closure (blocks such
    as `if ... {` in between are skipped) must be an argument of a call whose
    callee is a wrapper."""
    stack = []
    for k in range(pos):
        c = code[k]
        if c in "({[":
            stack.append(k)
        elif c in ")}]":
            if stack:
                stack.pop()
    for idx in range(len(stack) - 1, -1, -1):
        b = stack[idx]
        if code[b] != "{":
            continue
        head = code[max(0, b - 200):b].rstrip()
        if not re.search(r"\bfn\s*\([^()]*\)\s*(->\s*[^{}]*)?$", head):
            continue
        # The closure: its enclosing bracket must be the `(` of a wrapper call.
        for up in range(idx - 1, -1, -1):
            o = stack[up]
            if code[o] == "(":
                callee = re.search(r"([A-Za-z0-9_]+)\s*(\[[^\]]*\])?\s*$", code[max(0, o - 80):o])
                return bool(callee) and callee.group(1) in CLI_TC_WRAPPERS
            return False
        return False
    return False


def check_cli_seams(files: dict) -> list:
    """8. `.pionsig` / `.pionstub` are written only by `drv_publish_sig_stub`.
    9. Every type check goes through `drv_tc` (or `drv_tc_types` /
       `drv_tc_units` / `drv_tc_entry`): a raw call must sit in a closure
       passed directly to one of them.
    10. Only `drv_embed_read_file` reads embeds via `drv_embed_read_opened`.
       The provenance tree reader reuses the opened-file boundary check for
       source files. Other reads in `embed_drv.pion` are limited to the
       `.emb` record and the manifest version."""
    errs = []
    for fname, text in sorted(files.items()):
        code = _pion_code_only(text)
        spans = _fn_spans(code)
        line_of = lambda pos: code.count("\n", 0, pos) + 1
        for m in CLI_SIG_WRITE_RE.finditer(code):
            fn = _fn_at(spans, m.start())
            if fn != "drv_publish_sig_stub":
                errs.append(f"[sig-publish] compiler/src/cli/{fname}:{line_of(m.start())} (fn `{fn}`) writes a signature/stub; use `drv_publish_sig_stub`")
        for m in CLI_RAW_TC_RE.finditer(code):
            fn = _fn_at(spans, m.start())
            if fn in CLI_TC_WRAPPERS or re.match(r"(pub )?fn ", code[code.rfind("\n", 0, m.start()) + 1:m.start()].strip() + " "):
                continue
            if not _inside_tc_wrapper(code, m.start()):
                errs.append(f"[tc-entry] compiler/src/cli/{fname}:{line_of(m.start())} (fn `{fn}`) type-checks outside `drv_tc`")
        for m in re.finditer(r"\b(c_cli_embed_read|pion_cli_embed_read)(_with_fp)?\s*\(", code):
            if re.search(r"\bfn\s+$", code[code.rfind("\n", 0, m.start()) + 1:m.start()]):
                continue  # the `extern "C" fn` declaration itself
            fn = _fn_at(spans, m.start())
            if fname == "provenance_drv.pion" and fn == "drv_prov_frame_plain":
                continue  # hashes the opened file's buffer in place
            if fn != "drv_embed_read_opened":
                errs.append(f"[embed-read] compiler/src/cli/{fname}:{line_of(m.start())} (fn `{fn}`) opens an embedded file outside `drv_embed_read_opened`")
        for m in re.finditer(r"\bdrv_embed_read_opened\s*\(", code):
            fn = _fn_at(spans, m.start())
            if fname == "provenance_drv.pion" and fn == "drv_prov_read_source":
                continue
            if fn not in ("drv_embed_read_file", "drv_embed_read_opened"):
                errs.append(f"[embed-read] compiler/src/cli/{fname}:{line_of(m.start())} (fn `{fn}`) calls `drv_embed_read_opened` outside `drv_embed_read_file`")
        if fname == "embed_drv.pion":
            for m in re.finditer(r"\b(fs_read\w*|fs_mmap_ro|pion_cli_read_file\w*|c_cli_read_file\w*)\s*\(", code):
                fn = _fn_at(spans, m.start())
                if fn not in CLI_EMBED_READ_OK:
                    errs.append(f"[embed-read] compiler/src/cli/embed_drv.pion:{line_of(m.start())} (fn `{fn}`) reads a file outside `drv_embed_read_opened`")
    return errs


def cli_seams_self_test() -> list:
    """Violations each rule must catch, and forms it must accept."""
    bad = {
        "plain fn": "fn f() -> Unit {\n  let cr = check_source_files_full(\"p\", [], [])\n}\n",
        "closure not passed to a wrapper": "fn f() -> Unit {\n  let g = fn() {\n    check_source_files_full(\"p\", [], [])\n  }\n}\n",
        "after a finished wrapper call": "fn f() -> Unit {\n  let a = drv_tc_types(fn() { x() })\n  let g = fn() {\n    check_package_x(1)\n  }\n}\n",
        "wrapper named, not called": "fn f() -> Unit {\n  let h = drv_tc_types\n  let g = fn() {\n    check_source_files_full(\"p\", [], [])\n  }\n}\n",
        "wrapper state across fns": "fn a() -> Unit {\n  let x = drv_tc(world, None, None,\n}\n\nfn b() -> Unit {\n  let g = fn() {\n    check_source_files_full(\"p\", [], [])\n  }\n}\n",
        "core entry": "fn f() -> Unit {\n  let c = cli_compile_qbe_entry_opts(\"p\", [], [])\n}\n",
        "units": "fn f() -> Unit {\n  let c = cli_prepare_qbe_units_selective(\"p\")\n}\n",
        "parsed": "fn f() -> Unit {\n  let c = check_parsed_files_with_imports_mapped(\"p\")\n}\n",
        "nested closure in a wrapper closure": "fn f() -> Unit {\n  drv_tc_types(fn() {\n    let g = fn() { check_source_files_full(\"p\", [], []) }\n    g()\n  })\n}\n",
        "embed read outside": "fn other() -> Unit {\n  let r = c_cli_embed_read(p, r, 1L)\n}\n",
        "embed read with_fp outside": "fn other() -> Unit {\n  let r = c_cli_embed_read_with_fp(p, r, 1L, 0L)\n}\n",
        "read_opened caller": "fn other() -> Unit {\n  let r = drv_embed_read_opened(p, r, 1)\n}\n",
        "embed_drv fs_read": "fn drv_embed_x(world : World) -> Unit {\n  let t = fs_read(world, p)\n}\n",
        "embed_drv mmap": "fn drv_embed_x(world : World) -> Unit {\n  let t = fs_mmap_ro(world, p)\n}\n",
        "sig write": "fn f(world : World) -> Unit {\n  let _ = drv_write_cas_text_atomic(world, sig_path, s)\n}\n",
    }
    good = {
        "multi-line wrapper": "fn f() -> Unit {\n  let (cr, r) = drv_tc(world, Some(fn() { env() }), None, fn() {\n    check_source_files_full(\n      \"p\",\n      [],\n      [],\n    )\n  })\n}\n",
        "one-line wrapper": "fn f() -> Unit {\n  let cr = drv_tc_types(fn() { check_source_files_full(\"p\", [], []) })\n}\n",
        "branches inside a wrapper closure": "fn f() -> Unit {\n  let (cr, _) = drv_tc(world, None, None, fn() {\n    if t {\n      check_parsed_files_with_imports_types(a)\n    } else {\n      check_parsed_files_with_imports_mapped(a)\n    }\n  })\n}\n",
        "units and entry wrappers": "fn f() -> Unit {\n  let p = drv_tc_units(fn() { cli_prepare_qbe_units(n, p, s) })\n  let c = drv_tc_entry(fn() {\n    cli_compile_qbe_entry_opts(\n      n,\n    )\n  })\n}\n",
        "mention in a string or comment": "fn f() -> Unit {\n  // check_source_files_full(...) is wrapped elsewhere\n  let s = \"check_source_files_full(\"\n}\n",
        "the wrappers themselves": "fn drv_tc_units(prepare : () -> R) -> R {\n  prepare()\n}\n",
        "embed reads in place": "fn drv_embed_read_opened(path : String) -> Unit {\n  let p = c_cli_embed_read(a, b, c)\n  let q = c_cli_embed_read_with_fp(a, b, c, 0L)\n}\n\nfn drv_embed_read_file() -> Unit {\n  let x = drv_embed_read_opened(a, b, c)\n}\n\nfn drv_embed_read_emb(world : World) -> Unit {\n  let t = fs_read_if_exists(world, p)\n}\n",
    }
    errs = []
    prov = bad["read_opened caller"].replace("fn other(", "fn drv_prov_read_source(")
    if check_cli_seams({"provenance_drv.pion": prov}):
        errs.append("cli seams self-test: rejected the provenance source reader")
    if not check_cli_seams({"provenance_drv.pion": bad["read_opened caller"]}):
        errs.append("cli seams self-test: allowed a different provenance reader")
    if not check_cli_seams({"main.pion": prov}):
        errs.append("cli seams self-test: allowed the provenance reader in another file")
    frame = bad["embed read with_fp outside"].replace("fn other(", "unsafe fn drv_prov_frame_plain(")
    if check_cli_seams({"provenance_drv.pion": frame}):
        errs.append("cli seams self-test: rejected the provenance frame reader")
    if not check_cli_seams({"main.pion": frame}):
        errs.append("cli seams self-test: allowed the provenance frame reader in another file")
    if not check_cli_seams({"provenance_drv.pion": frame + bad["embed read with_fp outside"].replace("fn other(", "unsafe fn other(")}):
        errs.append("cli seams self-test: an unsafe fn hid behind the provenance frame reader")
    for label, src in bad.items():
        if not check_cli_seams({"embed_drv.pion" if "embed_drv" in label else "main.pion": src}):
            errs.append(f"cli seams self-test: not caught: {label}")
    for label, src in good.items():
        got = check_cli_seams({"embed_drv.pion": src})
        if got:
            errs.append(f"cli seams self-test: false positive ({label}): {got}")
    return errs


# 11. CAS entry class (SPEC.md §6 "Compiler Fingerprint"): the portable tag is
# born only in the semantic fingerprint and copied into a key only by
# `cas_tag_key`; split and merge select by that tag alone.
CAS_TAG_CALLERS = {"cas_portable_tag", "cas_tag_key", "drv_front_fp_of", "drv_compute_self_fp"}
CAS_TAG_READERS = {"cas_fp_is_semantic", "drv_is_cas_hex_key"}
CAS_KEY_FNS = {"cas_compute_key", "cas_compute_key_with", "cas_compute_unit_key", "drv_chunk_key", "drv_fsum_key", "embed_blob_obj_key", "drv_embed_k1"}
# Key functions whose local `fp` may be the ABI fallback: the class must come from the caller's fingerprint.
CAS_FALLBACK_FP_FNS = {"cas_compute_key", "cas_compute_key_with", "cas_compute_unit_key"}


# The CAS key builders are the whole cli package (split across files) and core/cas.pion.
# Exempt: the generated docs index (prose text) and the Wasm reader, whose 112 is the
# funcref valtype byte 0x70, not the class tag.
CAS_TAG_LITERAL_EXEMPT = {"cli/docs_index.pion"}
CAS_TAG_READ_EXEMPT = {"cli/docs_index.pion", "cli/diag_wasm.pion"}


def _cas_tag_scope(fname: str, exempt: set) -> bool:
    return fname == "core/cas.pion" or (fname.startswith("cli/") and fname not in exempt)


def check_cas_class(files: dict) -> list:
    """`files`: path under compiler/src -> text (non-test `.pion` only).
    11. The tag literal lives only in `cas_portable_tag` (among the key
        builders: every `cli/*.pion` and `core/cas.pion`), which only the
        semantic fingerprints and `cas_tag_key` call; only
        `cas_fp_is_semantic` and `drv_is_cas_hex_key` compare a code unit
        with it (every `cli/*.pion` and `core/cas.pion`); `cas_tag_key`
        decides through `cas_fp_is_semantic` (a verified `p<64 hex>`
        fingerprint, not a first letter); every
        sig/usig/ssa/obj/bin key function derives through `cas_tag_key`, and
        the ones with an ABI fallback pass the caller's fingerprint, never it."""
    errs = []
    bodies = {}
    for fname, text in sorted(files.items()):
        code = _pion_code_only(text)
        spans = _fn_spans(code)
        line_of = lambda pos: code.count("\n", 0, pos) + 1
        for nm, st, en in spans:
            bodies.setdefault(nm, code[st:en])
        for m in re.finditer(r'"p"', text if _cas_tag_scope(fname, CAS_TAG_LITERAL_EXEMPT) else ""):
            if code[m.start():m.end()] == '" "' and _fn_at(spans, m.start()) != "cas_portable_tag":
                errs.append(f"[cas-class] compiler/src/{fname}:{line_of(m.start())} (fn `{_fn_at(spans, m.start())}`) spells the class tag; call `cas_tag_key`")
        for m in re.finditer(r"\bcas_portable_tag\s*\(", code):
            fn = _fn_at(spans, m.start())
            if fn not in CAS_TAG_CALLERS:
                errs.append(f"[cas-class] compiler/src/{fname}:{line_of(m.start())} (fn `{fn}`) tags a key itself; only the semantic fingerprint carries the tag")
        if _cas_tag_scope(fname, CAS_TAG_READ_EXEMPT):
            for m in re.finditer(r"[!=]=\s*112\b", code):
                fn = _fn_at(spans, m.start())
                if fn not in CAS_TAG_READERS:
                    errs.append(f"[cas-class] compiler/src/{fname}:{line_of(m.start())} (fn `{fn}`) reads the class tag outside {sorted(CAS_TAG_READERS)}")
    if "cas_tag_key" not in bodies or "cas_fp_is_semantic(" not in bodies["cas_tag_key"]:
        errs.append("[cas-class] `cas_tag_key` is missing or does not decide through `cas_fp_is_semantic`")
    for nm in sorted(CAS_KEY_FNS):
        if nm not in bodies or "cas_tag_key(" not in bodies[nm]:
            errs.append(f"[cas-class] key function `{nm}` is missing or does not derive its key through `cas_tag_key`")
    for nm in sorted(CAS_FALLBACK_FP_FNS):
        if nm in bodies and re.search(r"\bcas_tag_key\(\s*fp\s*,", bodies[nm]):
            errs.append(f"[cas-class] `{nm}` tags from its ABI-fallback `fp`; pass the caller's `compiler_fp`")
    # The class comes from the fingerprint the key is hashed from: `cas_tag_key`'s
    # first argument is a plain variable `v` (never a literal or a conditional), and
    # `v` (or a `let w = ...v...` alias of it) is in the hashed expression itself —
    # the second argument, or a `StringBuilder` whose `.to_string()` is in it, via
    # `write_string` — not merely used somewhere else in the function.
    for nm, body in sorted(bodies.items()):
        if nm in ("cas_tag_key", "cas_fp_is_semantic", "cas_portable_tag"):
            continue
        for m in re.finditer(r"\bcas_tag_key\(\s*", body):
            rest = body[m.end():]
            am = re.match(r"([A-Za-z_][A-Za-z0-9_]*)\s*,", rest)
            if not am:
                errs.append(f"[cas-class] `{nm}` calls `cas_tag_key` with a first argument that is not a plain fingerprint variable")
                continue
            v = am.group(1)
            # The second argument: up to the `)` closing `cas_tag_key(`.
            depth, j, arg2 = 1, am.end(), ""
            while j < len(rest):
                c = rest[j]
                depth += 1 if c in "([{" else -1 if c in ")]}" else 0
                if depth == 0:
                    break
                arg2 += c
                j += 1
            before = body[:m.start()]
            names = {v} | {w for w in re.findall(r"\blet\s+(?:mut\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=[^\n]*\b" + v + r"\b", before) if w != "_"}
            builders = set(re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)\.to_string\(\)", arg2))
            hashed = any(re.search(r"\b" + n + r"\b", arg2) for n in names) or any(
                re.search(r"\b" + bld + r"\.write_string\(\s*" + n + r"\s*\)", before) for bld in builders for n in names)
            if not hashed:
                errs.append(f"[cas-class] `{nm}` tags from `{v}` but does not hash `{v}`")
    if not any(re.search(r"\bwasm_bin_key\s*=\s*cas_tag_key\(", b) for b in bodies.values()):
        errs.append("[cas-class] `wasm_bin_key` does not derive through `cas_tag_key`")
    return errs


# 12. Temporary names (SPEC.md §6 CAS): one naming rule, `<final>.tmp.<tag>`,
# produced only by `drv_tmp_path` and recognised only by
# `drv_pack_ci_is_transient_name`, so every sweep reclaims every temporary the
# compiler writes. No name may be spliced as `<x>.<word>.` + <something>
# (`.s.<stamp>`, `.ssa.<stamp>`, `.raw.<tag>`, `.pion_uc.<tag>`, ...) outside
# the functions that own another naming scheme, listed with the reason.
TMP_NAME_FN = "drv_tmp_path"
TMP_SPLICE_OWNERS = {
    "drv_tmp_path": "the one temporary name",
    "drv_make_out_stage": "`.pion_ld.<pid>.<seq>` output staging dirs (own lock protocol, recognised as transient)",
    "drv_make_ws_stage": "`.pion_ws.<pid>.<seq>` workspace staging dirs (own lock protocol, recognised as transient)",
    "drv_cleanup_stale_ws_stages_stats": "`.reaping.<pid>.<seq>` dirs being removed (recognised as transient)",
    "drv_close_ws_stage_at": "`.reaping.<pid>.<seq>` dirs being removed (recognised as transient)",
    "drv_ws_run_dag_ex": "`.reaping.<pid>.<seq>` dirs being removed (recognised as transient)",
    "drv_git_sweep_trash": "`.reaping.` dirs under the git cache trash (git cache, not a CAS bucket)",
    "drv_stage_private_obj_move": "`.part.<seq>` inside a session's private object stage (removed with the stage)",
    "drv_stage_private_obj_copy_verified": "`.part.<seq>` inside a session's private object stage (removed with the stage)",
}
TMP_BUILD_RES = [
    (re.compile(r'"[^"\n]*\.[A-Za-z_]+\."\s*\+'), "splices a `<x>.<word>.` + ... name"),
    (re.compile(r'\+\s*"\.[A-Za-z_]+\."'), "splices a `<x>.<word>.` + ... name"),
]


# 19. Sliced unit emission and group instance request recording go through
# `pkg_unit_emit` (and `pkg_unit_reuse` for replayed unit requests).
def check_slice_emit(files: dict) -> list:
    """`files`: path under compiler/src/cli -> text (non-test `.pion` only)."""
    errs = []
    for fname, text in sorted(files.items()):
        code = _pion_code_only(text)
        spans = _fn_spans(code)
        line_of = lambda pos: code.count("\n", 0, pos) + 1
        for m in re.finditer(r"\bpkg_emit_sliced\s*\(", code):
            if re.search(r"\bfn\s+$", code[code.rfind("\n", 0, m.start()) + 1:m.start()]):
                continue
            fn = _fn_at(spans, m.start())
            if fname == "pkg_pack.pion" and fn == "pkg_unit_emit":
                continue
            errs.append(f"[slice-emit] compiler/src/cli/{fname}:{line_of(m.start())} (fn `{fn}`) calls `pkg_emit_sliced` outside `pkg_unit_emit`")
        for m in re.finditer(r"\bqbe_pkg_groups_request\s*\(", code):
            fn = _fn_at(spans, m.start())
            if (fname == "pkg_pack.pion" and fn == "pkg_unit_emit") or (fname == "pkg_rec.pion" and fn == "pkg_unit_reuse"):
                continue
            errs.append(f"[slice-emit] compiler/src/cli/{fname}:{line_of(m.start())} (fn `{fn}`) calls `qbe_pkg_groups_request` outside `pkg_unit_emit`/`pkg_unit_reuse`")
    return errs


def slice_emit_self_test() -> list:
    errs = []
    good = {
        "pkg_pack.pion": "fn pkg_emit_sliced() -> Unit {}\nfn pkg_unit_emit() -> Unit {\n  pkg_emit_sliced()\n  qbe_pkg_groups_request()\n}\n",
        "pkg_rec.pion": "fn pkg_unit_reuse() -> Unit {\n  qbe_pkg_groups_request()\n}\n",
        "ws_dag.pion": "// pkg_emit_sliced() qbe_pkg_groups_request()\nfn f() -> Unit { let _ = \"pkg_emit_sliced()\" }\n",
    }
    if check_slice_emit(good):
        errs.append(f"slice emit self-test: false positive: {check_slice_emit(good)}")
    for label, files in [
        ("direct pkg_emit_sliced in ws_dag", {"ws_dag.pion": "fn drv_ws_emit_package() -> Unit {\n  pkg_emit_sliced()\n}\n"}),
        ("direct pkg_emit_sliced in reach_drv", {"reach_drv.pion": "fn drv_reach_rebuild_pkg_no_qbe() -> Unit {\n  pkg_emit_sliced()\n}\n"}),
        ("fake pkg_unit_emit in other file", {"other.pion": "fn pkg_unit_emit() -> Unit {\n  pkg_emit_sliced()\n}\n"}),
        ("direct qbe_pkg_groups_request in reach_drv", {"reach_drv.pion": "fn drv_reach_rebuild_pkg_no_qbe() -> Unit {\n  qbe_pkg_groups_request()\n}\n"}),
    ]:
        if not any("[slice-emit]" in e for e in check_slice_emit(files)):
            errs.append(f"slice emit self-test: not caught: {label}")
    return errs


def check_tmp_names(files: dict) -> list:
    """`files`: path under compiler/src/cli -> text (non-test `.pion` only).
    12. A temporary path is built only by `drv_tmp_path`."""
    errs = []
    for fname, text in sorted(files.items()):
        spans = _fn_spans(text)
        for rx, what in TMP_BUILD_RES:
            for m in rx.finditer(text):
                line_start = text.rfind("\n", 0, m.start()) + 1
                if text[line_start:m.start()].lstrip().startswith("//"):
                    continue
                fn = _fn_at(spans, m.start())
                if fn in TMP_SPLICE_OWNERS:
                    continue
                errs.append(f"[tmp-name] compiler/src/cli/{fname}:{text.count(chr(10), 0, m.start()) + 1} (fn `{fn}`) {what}; use `{TMP_NAME_FN}`")
    return errs


def tmp_names_self_test() -> list:
    good = 'fn drv_tmp_path(final_path : String, tag : String) -> String {\n  final_path + ".tmp." + tag\n}\n\nfn drv_w() -> Unit {\n  let t = drv_tmp_path(p + ".s", stamp)\n  // was p + ".tmp." + stamp\n  let k = drv_find_substr(name, ".tmp.", 0)\n}\n'
    bad = {
        "tmp literal": 'fn drv_w() -> Unit {\n  let t = p + ".tmp." + stamp\n}\n',
        "asm stamp": 'fn drv_w() -> Unit {\n  let a = obj + ".s." + stamp\n}\n',
        "ssa stamp": 'fn drv_w() -> Unit {\n  let a = dir + "/" + k + ".ssa." + tag\n}\n',
        "uc dir": 'fn drv_w() -> Unit {\n  let d = tb + "/.pion_uc." + tag\n}\n',
        "raw stamp": 'fn drv_w() -> Unit {\n  let r = bin + ".raw." + wasm_tag\n}\n',
    }
    errs = []
    if check_tmp_names({"main.pion": good}):
        errs.append(f"tmp names self-test: false positive: {check_tmp_names({'main.pion': good})}")
    for label, extra in bad.items():
        if not any("[tmp-name]" in e for e in check_tmp_names({"main.pion": good + "\n" + extra})):
            errs.append(f"tmp names self-test: not caught: {label}")
    return errs


# 13. The pionc that is installed or packaged is built in one place (SPEC.md §6 "Compiler
# Fingerprint": its link id hashes the linked objects, and how they are split depends on the
# command, e.g. --emit-ssa makes one whole-program object). Any other `build --release` of
# compiler/src/cli in a script, workflow or document is rejected. A guard against regressions,
# not an enforcement boundary: it reads text (a help message that quotes such a command is a
# false positive; a command whose inputs come from variables, or a list split over lines, is
# not seen).
PIONC_BUILD_ENTRY = "scripts/build-pionc-release.sh"
PIONC_BUILD_SCAN_RE = re.compile(r"\.(?:sh|py|yml|yaml|md|mjs|js)$")
PIONC_BUILD_DIRS = ("scripts/", ".github/", "docs/", "tools/", "benchmarks/")


def check_pionc_build(files: dict) -> list:
    """`files`: repository path -> text. A logical line (shell continuations joined) that runs
    `build` with `--release` on compiler/src/cli outside PIONC_BUILD_ENTRY is an error."""
    errs = []
    for path, text in sorted(files.items()):
        if path in (PIONC_BUILD_ENTRY, "scripts/check-invariants.sh"):  # the entry; this rule's own fixtures
            continue
        joined = re.sub(r"\\\r?\n", " ", text)
        for n, line in enumerate(joined.splitlines(), 1):
            if line.lstrip().startswith("#"):
                continue
            if re.search(r"\bbuild\b", line) and "--release" in line and re.search(r"src/cli\b", line):
                errs.append(f"[pionc-build] {path}: `{line.strip()[:120]}` builds a release pionc outside {PIONC_BUILD_ENTRY}; call it instead")
    return errs


def pionc_build_self_test() -> list:
    good = {
        PIONC_BUILD_ENTRY: '"$DRIVER" build --release -o "$OUTPUT" compiler/src/core compiler/src/cli\n',
        "scripts/build-release.sh": 'sh "$ROOT_DIR/scripts/build-pionc-release.sh" "$S1" "$OUT"\n# was: pionc build --release compiler/src/cli\n',
        "scripts/bootstrap.sh": '"$OUT_DIR/pionc1" build \\\n  --emit-ssa x -o "$OUT_DIR/pionc2" "$COMPILER_DIR/src/core" "$COMPILER_DIR/src/cli"\n',
        "scripts/bench.sh": '"$PIONC" build --release app -o x\n',
    }
    bad = {
        "one line": ("scripts/x.sh", 'pionc build --release -o out/p compiler/src/core compiler/src/cli\n'),
        "continued": ("scripts/x.sh", 'PION_CACHE_DIR=c "$S1" build --release \\\n  --emit-ssa a.ssa -o out/p compiler/src/core compiler/src/cli\n'),
        "python list": ("scripts/x.py", 'run([pionc, "build", "--release", "-o", rel, "compiler/src/core", "compiler/src/cli"])\n'),
        "workflow": (".github/workflows/x.yml", '        run: out/pionc2 build --release -o out/r "$PWD/compiler/src/core" "$PWD/compiler/src/cli"\n'),
    }
    errs = []
    if check_pionc_build(good):
        errs.append(f"pionc build self-test: false positive: {check_pionc_build(good)}")
    for label, (path, text) in bad.items():
        if not any("[pionc-build]" in e for e in check_pionc_build(dict(good, **{path: text}))):
            errs.append(f"pionc build self-test: not caught: {label}")
    return errs


# Incremental builds reuse what followed from bodies, so every reader of a body leaves a
# trace a later build compares (`pkg_asks.pion`, `stub_keep.pion`). A lowered body is
# handed out by two functions, which start with `pkg_body_read`. A body as written has no
# such door: its readers are listed here, by function and number of reads, with what
# records them. A new one is an error until it is shown to be recorded.
# Every module of core is looked at but those that only check, format, answer questions
# or work on another representation: nothing they find reaches a stub or an object.
BODY_OFFLINE = {"core/lean.pion", "core/lint.pion", "core/lint_antifootgun.pion", "core/lint_idioms.pion", "core/lint_structure.pion", "core/mutex_fix.pion",
                "core/query.pion", "core/query_types.pion", "core/reexport.pion", "core/stub_pos.pion"}
# Lowered functions and inline candidates, not declarations; so are the arms of a match,
# by any name that a loop over `arms` or an index gives them (`BODY_ARM_RE`).
BODY_LOWERED_RE = re.compile(r"(?:\blfn|\bclfn|\bcand|\bcands\[ci\]\.2|\br?arms\[[^\]]*\])\.body\b")
BODY_ARM_RE = re.compile(r"\b(?:for (?:\w+, )?(\w+) in (?:\w+\.)*r?arms\b|let (\w+) = (?:\w+\.)*r?arms\[)")
BODY_DOORS = {"pir_lower_fn_cached": "core/pir_qbe.pion", "pir_lower_fn_subst": "core/pir_decls.pion"}
BODY_CACHE_RE = re.compile(r"\b(?:stub_)?pir_fn_cache\b")
BODY_READS = {
    # The unit's own functions: their file is in its key.
    "own": {"collect_file_typed_feff_lines_ctx": 2, "unit_typed_feff_ast_is_stub_panic": 2,
            "pir_try_emit_extern_fn_decl": 1, "pir_try_emit_test_fn": 1, "pir_try_emit_bench_fn": 3, "qbe_decl_span_lines": 1},
    # Behind `pkg_body_read`, or a lookup that notes the body (`pkg_asks_read`).
    "noted": {"pir_lower_fn_subst": 1, "borrow_oi_lower": 1, "pir_get_inline_cand_in": 5,
              "pir_callee_returns_immortal_str": 1, "pir_resolve_citem": 1},
    # Generics, and through them only generics: `pkg_generic_reach`.
    "generic": {"pir_eq_mode": 2, "pir_guard_check_body": 2, "pkg_generic_reach": 1, "qbe_ensure_generic_eq_arith": 1,
                "qbe_fn_uses_option_depth": 1, "qbe_fn_uses_sync_or_container_inner": 1, "qbe_fn_uses_array_layout_inner": 2,
                "qbe_fn_uses_map_inner": 1, "qbe_generic_is_canon_unsafe": 2},
    # Digests that the records are made of.
    "digest": {"pkg_body_digest": 1, "stub_agg_facts": 1, "init_part_names": 1, "init_extern_decl": 1},
    # Compared by `stub_input_text` or as a whole (`StubInputs.masks`).
    "stub": {"fn_ret_may_pass": 4, "pur_analyze_fn": 1, "sig_feff_noesc_masks_x": 1},
    # Worked out again in every build: the text of stubs and signatures.
    "again": {"fn_hides_callee": 1, "agg_scan_fn": 2, "agg_fn_returns_fresh": 1, "fn_relays_payload": 2, "agg_top_let": 1, "agg_local_moves": 5,
              "sig_compute_borrow_effect_with_acc": 1, "xpkg_fn_is_inlinable_priv_leaf_view": 3, "xpkg_fn_inline_cost_tc": 2,
              "xpkg_fn_is_inlinable_priv_leaf_tc": 2, "xpkg_fn_is_inlinable_view": 5, "xpkg_fn_is_inlinable_tc": 2,
              "impl_inline_result_ok": 2, "stub_collect_reachable_priv_deps": 3, "emit_file_stub_with_syms": 2, "lg_fn_binds_strong": 1},
    # The checker: what one file's check takes from another's body goes through `fn_facts`
    # and `#edges`, and a file is checked again, or on demand, before its code is made.
    # `decl_codes` reads a body with an error in it: then nothing is made of the package.
    "check": {"mg_find_mut_globals": 4, "tc_check_mut_globals_concurrency": 4, "mg_check_boundary_decls": 4,
              "flat_body_returns_fresh": 1, "flat_body_preserves_param": 1,
              "uc_bound": 1, "uc_defer_fresh": 1, "uc_fn_fresh_why": 1, "agg_moves_let_go": 1, "uc_param_flow": 1, "uc_writes": 1,
              "check_package_with_imports_mapped_plan_qt": 1, "tc_check_pass3_and_finish": 22, "qualify_fn_info": 1, "decl_codes": 3,
              # (its own function's, as it is checked)
              "check_async_decl": 2,
              # (an order of constants that took types is not recorded: `INIT_BY_TYPES`)
              "init_fn_row": 1},
    # `body_skip.pion`: the way to a body that was left out, and the row it is left out by,
    # which follows from the text of its file.
    "door": {"body_at": 5, "test_body_at": 5, "body_size": 3, "body_row": 3, "body_may_skip": 3, "bodies_read": 3},
    # Only for Lean.
    "lean": {"sm_collect": 1, "lg_lower_fn": 1, "llbc_build": 2, "lg_propagate_all_eq_tparams": 1},
}
# A build may leave out a body of an unchanged file, so a reader takes it from `body_at`.
# These read the field: they meet a body only where it is parsed (of a checked, a generic
# or an extern function, or of one found small enough to be inlined), or tell from its
# being left out that it is not one of those.
BODY_FIELD = {fn for group in ("own", "generic", "door", "lean") for fn in BODY_READS[group]} | {
    "init_extern_decl", "pir_resolve_citem", "fn_ret_may_pass", "agg_scan_fn", "agg_local_moves", "agg_moves_let_go", "fn_relays_payload", "agg_top_let",
    "sig_compute_borrow_effect_with_acc", "xpkg_fn_is_inlinable_priv_leaf_view", "xpkg_fn_inline_cost_tc",
    "xpkg_fn_is_inlinable_priv_leaf_tc", "xpkg_fn_is_inlinable_view", "xpkg_fn_is_inlinable_tc", "impl_inline_result_ok",
    "lg_fn_binds_strong", "mg_find_mut_globals",
    "tc_check_mut_globals_concurrency", "mg_check_boundary_decls", "check_package_with_imports_mapped_plan_qt",
    "tc_check_pass3_and_finish", "qualify_fn_info", "decl_codes"}
# Makes, shares, saves and cuts of the cache, and an emitted function taking its own entry.
BODY_CACHE_USES = {"lg_new": 1, "llbc_input_new": 1, "emit_pkg_cache_new": 1, "check_package_with_imports_mapped_plan_qt": 1,
                   "pir_lower_fn_cached": 3, "pir_try_emit_fn_decl": 2, "pir_lg_new": 1, "qbe_pkg_unit_begin": 2, "pkg_judge_let_go": 1,
                   "sig_resolve_xpkg_feff_with_priv": 2, "sig_stub_save_pir": 4}


def _pion_fns(text: str):
    """(name, its lines without comments and string contents) of each top-level function."""
    name, lines = "", []
    for line in _pion_code_only(text).splitlines():
        m = re.match(r"(?:pub )?(?:unsafe )?fn\s*(?:\[[^\]]*\]\s*)?([\w:]+)", line)
        if m:
            if name:
                yield name, lines
            name, lines = m.group(1), []
        if name:
            lines.append(line)
    if name:
        yield name, lines


def check_body_reads(files: dict) -> list:
    """files: src-relative path -> text of the compiler's non-test modules."""
    errs, reads, uses = [], {}, {}
    allowed = {fn: n for group in BODY_READS.values() for fn, n in group.items()}
    for path, text in sorted(files.items()):
        if not path.startswith("core/") or path in BODY_OFFLINE or path.endswith("_test.pion"):
            continue
        for fn, lines in _pion_fns(text):
            body = "\n".join(lines)
            if BODY_DOORS.get(fn) == path:
                first = body.partition("{\n")[2].strip().split("\n")[0]
                if not re.match(r"if !pkg_body_read\(\w+, tc, fd\) \{ return None \}$", first):
                    errs.append(f"[body-reads] {path}: {fn} must start with if !pkg_body_read(...) {{ return None }}")
            n = len(re.findall(r"\.body\b", body)) - len(BODY_LOWERED_RE.findall(body))
            for arm in {a or b for a, b in BODY_ARM_RE.findall(body)}:
                n -= len(re.findall(rf"(?<![\w.]){arm}\.body\b", body))
            if n and fn in allowed and fn not in BODY_FIELD:
                errs.append(f"[body-reads] {path}: {fn} reads the field `body`, which a build may have left out; call body_at")
            n += len(re.findall(r"\b(?:test_)?body_at\(", body))
            if n:
                reads[fn] = reads.get(fn, 0) + n
            n = len(BODY_CACHE_RE.findall(body))
            if n:
                uses[fn] = uses.get(fn, 0) + n
    for fn, n in sorted(reads.items()):
        if n > allowed.get(fn, 0):
            errs.append(f"[body-reads] {fn} reads the body of a declaration {n} times (listed: {allowed.get(fn, 0)}); take it lowered "
                        "(pir_lower_fn_cached), or show what records the read and list it in BODY_READS")
    for fn, n in sorted(uses.items()):
        if n > BODY_CACHE_USES.get(fn, 0):
            errs.append(f"[body-reads] {fn} goes to the cache of lowered bodies past pkg_body_read; call pir_lower_fn_cached")
    return errs


def body_reads_self_test() -> list:
    base = {
        "core/pir_qbe.pion": "fn pir_lower_fn_cached(lg : LG) -> Int {\n  if !pkg_body_read(lg, tc, fd) { return None }\n  lg.pir_fn_cache.get(key)\n}\n",
        "core/pir_decls.pion": "fn pir_lower_fn_subst(\n  g : LG,\n) -> Int {\n  if !pkg_body_read(g, tc, fd) { return None }\n  lb_stmts(b, body_at(fd))\n}\n",
        "core/pir_x.pion": "fn walk(lfn : LFnDef) -> Int {\n  // fd.body is not read\n  for a in arms { walk(a.body) }\n  walk(lfn.body)\n}\n",
    }
    door = "  if !pkg_body_read(lg, tc, fd) { return None }\n"
    bad = {
        "a new reader of a body": ("core/sig_p2.pion", "fn fresh_look(fd : FnDecl) -> Int {\n  fd.body.length()\n}\n"),
        "through a lookup": ("core/pir_x.pion", "fn fresh_look(fi : FnInfo) -> Int {\n  scan(fi.decl.body)\n}\n"),
        "one read more in a listed function": ("core/borrow_oi.pion", "fn borrow_oi_lower(cfd : FnDecl) -> Int {\n  f(body_at(cfd)) + g(body_at(cfd))\n}\n"),
        "the field where a body may be left out": ("core/borrow_oi.pion", "fn borrow_oi_lower(cfd : FnDecl) -> Int {\n  f(cfd.body)\n}\n"),
        "a new reader through the door": ("core/sig_p2.pion", "fn fresh_look(fd : FnDecl) -> Int {\n  scan(body_at(fd))\n}\n"),
        "the cache read directly": ("core/stub_keep.pion", "fn quick(lg : LG) -> Int {\n  lg.pir_fn_cache.get(key)\n}\n"),
        "the seeds read directly": ("core/pir_x.pion", "fn quick(tc : TypeChecker) -> Int {\n  tc.stub_pir_fn_cache.get(key)\n}\n"),
        "a door that no longer notes": ("core/pir_qbe.pion", base["core/pir_qbe.pion"].replace(door, "")),
        "under the name of an arm": ("core/borrow_oi.pion", "fn fresh_look(a : FnDecl) -> Int {\n  scan(a.body)\n}\n"),
        "next to an arm": ("core/sig_p2.pion", "fn fresh_look(c : FnDecl) -> Int {\n  for a in arms { scan(a.body) }\n  scan(c.body)\n}\n"),
        "in a module of another name": ("core/inline_rc.pion", "fn fresh_look(fd : FnDecl) -> Int {\n  scan(fd.body)\n}\n"),
        "in a new module": ("core/fresh.pion", "fn fresh_look(fi : FnInfo) -> Int {\n  scan(fi.decl.body)\n}\n"),
        "a door that does not stop": ("core/pir_qbe.pion", base["core/pir_qbe.pion"].replace(door, "  let _ = pkg_body_read(lg, tc, fd)\n")),
        "a door that returns first": ("core/pir_qbe.pion", base["core/pir_qbe.pion"].replace(door, "  if hit { return seed }\n" + door)),
    }
    errs = []
    if check_body_reads(base):
        errs.append(f"body reads self-test: false positive: {check_body_reads(base)}")
    for label, (path, text) in bad.items():
        if not check_body_reads(dict(base, **{path: text})):
            errs.append(f"body reads self-test: not caught: {label}")
    return errs


def cas_class_self_test() -> list:
    base = {
        "core/cas.pion": 'pub fn cas_portable_tag() -> String {\n  "p"\n}\n\npub fn cas_fp_is_semantic(fp : String) -> Bool {\n  fp.code_unit_at(0) == 112\n}\n\npub fn cas_tag_key(fp : String, h : String) -> String {\n  if cas_fp_is_semantic(fp) { cas_portable_tag() + h } else { h }\n}\n\npub fn cas_compute_key_with() -> String {\n  let fp = if compiler_fp.length() > 0 { compiler_fp } else { abi() }\n  cas_tag_key(compiler_fp, hash_fn(fp))\n}\n\npub fn cas_compute_key() -> String {\n  let fp = if compiler_fp.length() > 0 { compiler_fp } else { abi() }\n  sb.write_string(fp)\n  cas_tag_key(compiler_fp, cas_sha256_hex(sb.to_string()))\n}\n\npub fn cas_compute_unit_key() -> String {\n  sb.write_string(compiler_fp)\n  cas_tag_key(compiler_fp, cas_sha256_hex(sb.to_string()))\n}\n\npub fn embed_blob_obj_key() -> String {\n  cas_tag_key(fp, sha256_hex(fp + h))\n}\n',
        "cli/main.pion": 'fn drv_chunk_key() -> String {\n  cas_tag_key(fp, sha256_hex(fp + h))\n}\n\nfn drv_fsum_key() -> String {\n  sb.write_string(fp)\n  cas_tag_key(fp, sha256_hex(sb.to_string()))\n}\n\nfn drv_embed_k1() -> String {\n  cas_tag_key(k0, sha256_hex(k0 + h))\n}\n\nfn drv_front_fp_of() -> String {\n  cas_portable_tag() + x\n}\n\nfn drv_build() -> Unit {\n  let wasm_bin_key = cas_tag_key(a, sha256_hex(a + b))\n  let s = "q" // "p"\n}\n',
    }
    bad = {
        "tag literal": ("cli/main.pion", 'fn drv_obj_key() -> String {\n  "p" + h\n}\n', False),
        "tag call": ("cli/main.pion", 'fn drv_obj_key() -> String {\n  cas_portable_tag() + h\n}\n', False),
        "tag read": ("cli/main.pion", 'fn drv_is_portable(k : String) -> Bool {\n  str_code_at(k, 0) == 112\n}\n', False),
        "tag literal outside main.pion": ("cli/unit_build.pion", 'fn drv_obj_key() -> String {\n  "p" + h\n}\n', False),
        "tag read outside main.pion": ("cli/ws_dag.pion", 'fn drv_is_portable(k : String) -> Bool {\n  str_code_at(k, 0) != 112\n}\n', False),
        "untagged key fn": ("core/cas.pion", 'pub fn cas_compute_unit_key() -> String {\n  cas_sha256_hex(s)\n}\n', True),
        "untagged key_with fn": ("core/cas.pion", 'pub fn cas_compute_key_with() -> String {\n  hash_fn(s)\n}\n', True),
        "first-letter tag check": ("core/cas.pion", 'pub fn cas_tag_key(fp : String, h : String) -> String {\n  if fp.code_unit_at(0) == 112 { cas_portable_tag() + h } else { h }\n}\n', True),
        "ABI fallback tagged": ("core/cas.pion", 'pub fn cas_compute_key() -> String {\n  cas_tag_key(fp, h)\n}\n', True),
        "ABI fallback tagged in key_with": ("core/cas.pion", 'pub fn cas_compute_key_with() -> String {\n  cas_tag_key(fp, h)\n}\n', True),
        "class from a conditional": ("cli/main.pion", 'fn drv_build() -> Unit {\n  let wasm_bin_key = cas_tag_key(if raw { wasm_fp } else { "" }, sha256_hex(wasm_fp + x))\n}\n', True),
        "class from an unhashed fingerprint": ("cli/main.pion", 'fn drv_chunk_key() -> String {\n  cas_tag_key(front, sha256_hex("chunk-v1|" + host))\n}\n', True),
        "fingerprint used but not hashed": ("cli/main.pion", 'fn drv_chunk_key() -> String {\n  let _ = "trace:" + chunk_fp\n  let t = "x" + chunk_fp\n  cas_tag_key(chunk_fp, sha256_hex("chunk-v1|" + text))\n}\n', True),
        "fingerprint written to another builder": ("cli/main.pion", 'fn drv_fsum_key() -> String {\n  log.write_string(fp)\n  cas_tag_key(fp, sha256_hex(sb.to_string()))\n}\n', True),
    }
    errs = []
    if check_cas_class(base):
        errs.append(f"cas class self-test: false positive: {check_cas_class(base)}")
    for label, (fname, extra, replace) in bad.items():
        files = dict(base)
        if replace:
            name = re.search(r"fn (\w+)", extra).group(1)
            files[fname] = re.sub(r"(pub )?fn " + name + r"\(.*?\n}\n", lambda _m: extra, files[fname], flags=re.S)
            assert extra in files[fname], label
        else:
            files[fname] = files.get(fname, "") + "\n" + extra
        if not any("[cas-class]" in e for e in check_cas_class(files)):
            errs.append(f"cas class self-test: not caught: {label}")
    return errs


# 14. Size ceilings every CI platform must carry (benchmarks/example-size.tsv). The archive
# libpionrt.a has no gate of its own: these rows are the runtime's only size gate, so a CI
# platform whose row is deleted or never added would lose it in silence. "A target without
# a row prints its figure ungated" holds only for targets CI does not build on (rv64, cross).
SIZE_TSV = "benchmarks/example-size.tsv"
SIZE_CI_TARGETS = ("linux-x86_64", "linux-arm64", "darwin-arm64", "windows-x86_64", "windows-arm64")
SIZE_REQUIRED_EXAMPLES = ("libpionrt", "hello")


def check_size_rows(text: str) -> list:
    errs = []
    have = set()
    for n, line in enumerate(text.splitlines(), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        cols = line.split("\t")
        if (
            len(cols) < 3
            or not cols[0]
            or cols[0] != cols[0].strip()
            or not cols[1]
            or cols[1] != cols[1].strip()
            or not cols[2].isdigit()
        ):
            errs.append(f"[size-rows] {SIZE_TSV}:{n}: want `example<TAB>target<TAB>ceiling[<TAB>cc]` with no whitespace around keys or ceiling, got `{line.strip()[:80]}`")
            continue
        have.add((cols[0], cols[1]))
    for t in SIZE_CI_TARGETS:
        for ex in SIZE_REQUIRED_EXAMPLES:
            if (ex, t) not in have:
                errs.append(f"[size-rows] {SIZE_TSV}: no `{ex}` row for CI target {t}; every CI target is gated on {' and '.join(SIZE_REQUIRED_EXAMPLES)} (hello: the runner's `[SUMMARY] example-size:` figure + 1%, or + 5% on Windows; libpionrt: the 48 KiB guardrail, 52 KiB on Windows)")
    return errs


def size_rows_self_test() -> list:
    good = "# c\n" + "".join(f"{ex}\t{t}\t100\tcc 1\n" for t in SIZE_CI_TARGETS for ex in SIZE_REQUIRED_EXAMPLES) + "hello\tlinux-riscv64\t5\n"
    errs = []
    if check_size_rows(good):
        errs.append(f"size rows self-test: false positive: {check_size_rows(good)}")
    bad = {
        "missing libpionrt row": good.replace("libpionrt\tdarwin-arm64\t100\tcc 1\n", ""),
        "missing hello row": good.replace("hello\twindows-arm64\t100\tcc 1\n", ""),
        "row commented out": good.replace("hello\tlinux-arm64", "# hello\tlinux-arm64"),
        "ceiling not a number": good.replace("libpionrt\tlinux-x86_64\t100", "libpionrt\tlinux-x86_64\tTBD"),
        "trailing space in example key": good.replace("libpionrt\tlinux-x86_64", "libpionrt \tlinux-x86_64"),
        "leading space in target key": good.replace("hello\tlinux-arm64", "hello\t linux-arm64"),
        "empty table": "# only comments\n",
    }
    for label, text in bad.items():
        if not any("[size-rows]" in e for e in check_size_rows(text)):
            errs.append(f"size rows self-test: not caught: {label}")
    return errs


# 16. ARM64 RC entry stubs: the registers the backend may call pion_rc_{dec,inc}_xN
# for (`ARM64_RCSTUB_REGS` in vendor/qbe/arm64/emit.c) are exactly the stubs
# runtime/pion_rt.c defines (`PION_RCSTUB2(n)`), never x0, x16-x18, x29 or x30 (a
# veneer may clobber x16/x17, x18 is the platform's, bl writes x30), and the stubs
# come after pion_rc_dec (never ahead of the `__LINE__` users at the top of the file).
RC_STUB_EMIT = "vendor/qbe/arm64/emit.c"
RC_STUB_RT = "runtime/pion_rt.c"
RC_STUB_RANGE_RE = re.compile(r"\(BIT\(R(\d+) - R(\d+) \+ 1\) - 1\) << R(\d+)")
RC_STUB_RT_RE = re.compile(r"PION_RCSTUB2\((\d+)\)")


def check_rc_stubs(emit: str, rt: str) -> list:
    errs = []
    m = re.search(r"#define ARM64_RCSTUB_REGS((?:.*\\\n)*.*)", emit)
    if not m and "PION_RCSTUB2" not in rt:
        return errs
    if not m:
        return [f"[rc-stubs] {RC_STUB_RT} defines RC stubs but {RC_STUB_EMIT} has no ARM64_RCSTUB_REGS"]
    qbe = set()
    for hi, lo, sh in RC_STUB_RANGE_RE.findall(m.group(1)):
        if lo != sh:
            errs.append(f"[rc-stubs] {RC_STUB_EMIT}: range R{lo}..R{hi} shifted by R{sh}")
        qbe.update(range(int(lo), int(hi) + 1))
    if not qbe:
        errs.append(f"[rc-stubs] {RC_STUB_EMIT}: ARM64_RCSTUB_REGS names no `((BIT(Rh - Rl + 1) - 1) << Rl)` range")
    rest = re.sub(r"[\s()|\\]", "", RC_STUB_RANGE_RE.sub("", m.group(1)))
    if not rest and re.search(r"\|\s*\|", m.group(1)):
        rest = "||"
    if rest:
        errs.append(f"[rc-stubs] {RC_STUB_EMIT}: ARM64_RCSTUB_REGS must be `|` of `((BIT(Rh - Rl + 1) - 1) << Rl)` ranges only, found `{rest[:40]}`")
    use = rt.find("__asm__(PION_RCSTUBS_BEGIN")
    rtset = {int(n) for n in RC_STUB_RT_RE.findall(rt[use:])} if use >= 0 else set()
    if qbe != rtset:
        errs.append(f"[rc-stubs] backend stub registers {sorted(qbe)} != runtime stubs {sorted(rtset)} ({RC_STUB_EMIT} ARM64_RCSTUB_REGS vs {RC_STUB_RT} PION_RCSTUB2)")
    bad = sorted(qbe & {0, 16, 17, 18, 29, 30})
    if bad:
        errs.append(f"[rc-stubs] stub registers {bad} (x0 is the argument, x16/x17 a veneer may clobber, x18 the platform's, x29/x30 the frame and link)")
    dec = rt.find("void pion_rc_dec(void *obj) {")
    if use >= 0 and (dec < 0 or use < dec):
        errs.append(f"[rc-stubs] {RC_STUB_RT}: the stubs must follow pion_rc_dec")
    return errs


def rc_stubs_self_test() -> list:
    emit = "#define ARM64_RCSTUB_REGS \\\n\t(((BIT(R15 - R1 + 1) - 1) << R1) | ((BIT(R28 - R19 + 1) - 1) << R19))\n"
    regs = list(range(1, 16)) + list(range(19, 29))
    rt = "void pion_rc_dec(void *obj) {\n}\n__asm__(PION_RCSTUBS_BEGIN\n" + " ".join(f"PION_RCSTUB2({r})" for r in regs) + "\n    PION_RCSTUBS_END);\n"
    errs = []
    if check_rc_stubs(emit, rt):
        errs.append(f"rc stubs self-test: false positive: {check_rc_stubs(emit, rt)}")
    if check_rc_stubs("", "int x;\n"):
        errs.append("rc stubs self-test: flagged a checkout without stubs")
    bad = {
        "runtime lacks x28": (emit, rt.replace(" PION_RCSTUB2(28)", "")),
        "backend lacks x1-x15": (emit.replace("((BIT(R15 - R1 + 1) - 1) << R1) | ", ""), rt),
        "x16 in both": (emit.replace("R15 - R1", "R16 - R1"), rt.replace("PION_RCSTUB2(15)", "PION_RCSTUB2(15) PION_RCSTUB2(16)")),
        "stubs ahead of pion_rc_dec": (emit, rt[rt.index("__asm__"):] + rt[:rt.index("__asm__")]),
        "runtime stubs, no backend set": ("", rt),
        "extra term in the mask": (emit.replace("<< R19))", "<< R19) | BIT(IP0))"), rt),
        "|| between ranges": (emit.replace("<< R1) | (", "<< R1) || ("), rt),
    }
    for label, (e, r) in bad.items():
        if not any("[rc-stubs]" in x for x in check_rc_stubs(e, r)):
            errs.append(f"rc stubs self-test: not caught: {label}")
    return errs


# 17. x86_64 RC entry stubs: the registers the backend may call
# pion_rc_{dec,inc}_<reg> for (`AMD64_RCSTUB_REGS` in vendor/qbe/amd64/emit.c, ranges of
# the `enum Amd64Reg` order, checked against vendor/qbe/amd64/all.h) are exactly the stubs runtime/pion_rt.c defines
# (`PION_X64_RCSTUB2` / `PION_WIN_RCSTUB2`), excluding the argument (rdi / rcx), rsp and rbp, and come
# after pion_rc_dec (never ahead of the `__LINE__` users at the top of the file).
RC_X64_EMIT = "vendor/qbe/amd64/emit.c"
RC_X64_ORDER = ["RAX", "RCX", "RDX", "RSI", "RDI", "R8", "R9", "R10", "R11",
                "RBX", "R12", "R13", "R14", "R15", "RBP", "RSP"]
RC_X64_RANGE_RE = re.compile(r"\(BIT\((R\w+) - (R\w+) \+ 1\) - 1\) << (R\w+)")


RC_X64_ALLH = "vendor/qbe/amd64/all.h"


def check_rc_x64_order(allh: str) -> list:
    """`enum Amd64Reg` in vendor/qbe/amd64/all.h lists RAX..RSP in RC_X64_ORDER's order."""
    m = re.search(r"enum Amd64Reg \{(.*?)\};", allh, re.S)
    if not m:
        return [f"[rc-stubs-x64] {RC_X64_ALLH}: no `enum Amd64Reg`"]
    body = re.sub(r"/\*.*?\*/", "", m.group(1), flags=re.S)
    names = [n for n in re.findall(r"\b([A-Z][A-Z0-9_]*)\b\s*(?:=[^,]*)?,", body)]
    names = [n for n in names if n != "RXX"]
    if names[:len(RC_X64_ORDER)] != RC_X64_ORDER:
        return [f"[rc-stubs-x64] {RC_X64_ALLH}: enum Amd64Reg starts {names[:len(RC_X64_ORDER)]}, check-invariants.sh RC_X64_ORDER is {RC_X64_ORDER}"]
    return []


def check_rc_stubs_x64(emit: str, rt: str) -> list:
    if "RCSTUB_REGS" not in emit and "PION_X64_RCSTUB2(" not in rt and "PION_WIN_RCSTUB2(" not in rt:
        return []
    return (check_rc_abi(emit, rt, "AMD64_RCSTUB_REGS", "PION_X64_RCSTUB2", "rdi") +
            check_rc_abi(emit, rt, "AMD64_WIN_RCSTUB_REGS", "PION_WIN_RCSTUB2", "rcx"))


def check_rc_abi(emit, rt, mask, macro, arg):
    errs = []
    m = re.search(r"#define " + mask + r"((?:.*\\\n)*.*)", emit)
    if not m:
        return [f"[rc-stubs-x64] {RC_X64_EMIT} has no {mask}"]
    block = re.search(r'__asm__\((?:"\.pushsection \.text\\n")?\s*' + macro + r'\(.*?\);', rt, re.S)
    if not block:
        return [f"[rc-stubs-x64] {RC_STUB_RT} has no asm block of {macro}"]
    qbe = set()
    for hi, lo, sh in RC_X64_RANGE_RE.findall(m.group(1)):
        if lo != sh:
            errs.append(f"[rc-stubs-x64] {RC_X64_EMIT}: range {lo}..{hi} shifted by {sh}")
        if lo not in RC_X64_ORDER or hi not in RC_X64_ORDER or RC_X64_ORDER.index(lo) > RC_X64_ORDER.index(hi):
            errs.append(f"[rc-stubs-x64] {RC_X64_EMIT}: bad range {lo}..{hi}")
            continue
        qbe.update(r.lower() for r in RC_X64_ORDER[RC_X64_ORDER.index(lo):RC_X64_ORDER.index(hi) + 1])
    if not qbe:
        errs.append(f"[rc-stubs-x64] {RC_X64_EMIT}: {mask} names no `((BIT(Rh - Rl + 1) - 1) << Rl)` range")
    rest = re.sub(r"[\s()|\\]", "", RC_X64_RANGE_RE.sub("", m.group(1)))
    if not rest and re.search(r"\|\s*\|", m.group(1)):
        rest = "||"
    if rest:
        errs.append(f"[rc-stubs-x64] {RC_X64_EMIT}: {mask} must be `|` of `((BIT(Rh - Rl + 1) - 1) << Rl)` ranges only, found `{rest[:40]}`")
    rtset = re.findall(macro + r"\((\w+)\)", block.group())
    expected = {r.lower() for r in RC_X64_ORDER} - {arg, "rsp", "rbp"}
    if qbe != expected or sorted(rtset) != sorted(expected):
        errs.append(f"[rc-stubs-x64] {mask} {sorted(qbe)}, {macro} {sorted(rtset)}, expected {sorted(expected)}")
    dec = rt.find("void pion_rc_dec(void *obj) {")
    if dec < 0 or block.start() < dec:
        errs.append(f"[rc-stubs-x64] {RC_STUB_RT}: the stubs must follow pion_rc_dec")
    return errs


def rc_stubs_x64_self_test() -> list:
    emit = "#define AMD64_RCSTUB_REGS \\\n\t(((BIT(RSI - RAX + 1) - 1) << RAX) | ((BIT(R15 - R8 + 1) - 1) << R8))\n"
    regs = ["rax", "rcx", "rdx", "rsi", "r8", "r9", "r10", "r11", "rbx", "r12", "r13", "r14", "r15"]
    rt = ("void pion_rc_dec(void *obj) {\n}\n__asm__(\".pushsection .text\\n\"\n    "
          + " ".join(f"PION_X64_RCSTUB2({r})" for r in regs) + "\n    \".popsection\\n\");\n")
    emit += "#define AMD64_WIN_RCSTUB_REGS (((BIT(RAX - RAX + 1) - 1) << RAX) | ((BIT(R15 - RDX + 1) - 1) << RDX))\n"
    rt += "__asm__(\n    " + " ".join(f"PION_WIN_RCSTUB2({r})" for r in regs).replace("(rcx)", "(rdi)") + '\n    ".text\\n");\n'
    allh = "enum Amd64Reg {\n\tRAX = RXX+1, /* caller-save */\n\t" + ",\n\t".join(RC_X64_ORDER[1:]) + ",\n\n\tXMM0, /* sse */\n};\n"
    errs = []
    if check_rc_x64_order(allh):
        errs.append(f"rc stubs x64 self-test: false positive on the enum: {check_rc_x64_order(allh)}")
    if not check_rc_x64_order(allh.replace("RBX,\n\tR12", "R12,\n\tRBX")):
        errs.append("rc stubs x64 self-test: not caught: enum order drifted (RBX after R12)")
    if not check_rc_x64_order(""):
        errs.append("rc stubs x64 self-test: not caught: no enum Amd64Reg")
    if check_rc_stubs_x64(emit, rt):
        errs.append(f"rc stubs x64 self-test: false positive: {check_rc_stubs_x64(emit, rt)}")
    if check_rc_stubs_x64("", "int x;\n"):
        errs.append("rc stubs x64 self-test: flagged a checkout without stubs")
    bad = {
        "Windows names rcx": (emit, rt.replace("PION_WIN_RCSTUB2(rdi)", "PION_WIN_RCSTUB2(rcx)")),
        "Windows backend includes rcx": (emit.replace("RAX - RAX", "RCX - RAX"), rt),
        "runtime lacks r15": (emit, rt.replace(" PION_X64_RCSTUB2(r15)", "")),
        "backend lacks rax-rsi": (emit.replace("((BIT(RSI - RAX + 1) - 1) << RAX) | ", ""), rt),
        "rdi in both": (emit.replace("RSI - RAX", "RDI - RAX"), rt.replace("PION_X64_RCSTUB2(rsi)", "PION_X64_RCSTUB2(rsi) PION_X64_RCSTUB2(rdi)")),
        "rbp in both": (emit.replace("R15 - R8", "RBP - R8"), rt.replace("PION_X64_RCSTUB2(r15)", "PION_X64_RCSTUB2(r15) PION_X64_RCSTUB2(rbp)")),
        "stubs ahead of pion_rc_dec": (emit, rt[rt.index("__asm__"):] + rt[:rt.index("__asm__")]),
        "runtime stubs, no backend set": ("", rt),
        "backend set, no runtime stubs": (emit, "void pion_rc_dec(void *obj) {\n}\n"),
        "extra term in the mask": (emit.replace("<< R8))", "<< R8) | BIT(RDI))"), rt),
        "|| between ranges": (emit.replace("<< RAX) | (", "<< RAX) || ("), rt),
        "range shifted": (emit.replace("<< R8)", "<< R9)"), rt),
    }
    for label, (e, r) in bad.items():
        if not any("[rc-stubs-x64]" in x for x in check_rc_stubs_x64(e, r)):
            errs.append(f"rc stubs x64 self-test: not caught: {label}")
    return errs


# 15. A shell script that sets `trap ... EXIT` must not `exec` another program: `exec`
# replaces the shell, so the trap never runs (its `mktemp -d` leaks on every run) and a
# heredoc feeding the new program is written by a child nobody reaps. Only the script's own
# top-level code counts: heredoc bodies (wrapper scripts it writes), quoted strings
# (`sh -c '...; exec x'`), comments, `( exec x )` subshells and fd-only `exec 3<> f` are not
# the script replacing itself.
TRAP_EXEC_DIRS = ("scripts/", "tests/")
_SH_CMD_POS = r"(?:^|[;&|{]|\b(?:then|do|else)\b)\s*"
TRAP_EXIT_RE = re.compile(_SH_CMD_POS + r"trap\s+\S.*?\s(?:EXIT|0)(?=\s|;|$)")
SH_EXEC_RE = re.compile(_SH_CMD_POS + r"exec\s+(\S+)")


def _sh_top_level_lines(text: str) -> list:
    """Each line's top-level shell code: quoted text, command substitutions and comments
    become `_`, heredoc bodies become empty lines."""
    out = []
    stack = []  # "'", '"', "`", or "(" (command substitution; with its paren depth)
    depth = []
    heredocs = []  # (delimiter, strip_tabs) pending for the lines after this one
    lines = text.split("\n")
    i = 0
    while i < len(lines):
        line = lines[i]
        buf = []
        j = 0
        n = len(line)
        while j < n:
            c = line[j]
            top = stack[-1] if stack else ""
            if top == "'":
                if c == "'":
                    stack.pop()
                buf.append("_")
                j += 1
                continue
            if c == "\\" and top != "'":
                buf.append("__"[: min(2, n - j)])
                j += 2
                continue
            if top == '"':
                if c == '"':
                    stack.pop()
                elif line.startswith("$(", j):
                    stack.append("(")
                    depth.append(0)
                    buf.append("__")
                    j += 2
                    continue
                elif c == "`":
                    stack.append("`")
                buf.append("_")
                j += 1
                continue
            if top == "`" and c == "`":
                stack.pop()
                buf.append("_")
                j += 1
                continue
            # normal code (top level, `$(...)` or backticks)
            if c == "#" and (j == 0 or line[j - 1] in " \t;&|("):
                break
            if c in "'\"`":
                stack.append(c)
                buf.append("_")
                j += 1
                continue
            if line.startswith("$(", j):
                stack.append("(")
                depth.append(0)
                buf.append("__")
                j += 2
                continue
            if top == "(":
                if c == "(":
                    depth[-1] += 1
                elif c == ")":
                    if depth[-1] == 0:
                        stack.pop()
                        depth.pop()
                    else:
                        depth[-1] -= 1
            if line.startswith("<<", j) and not line.startswith("<<<", j):
                m = re.match(r"<<(-?)\s*(['\"]?)\\?([A-Za-z_][A-Za-z0-9_]*)\2", line[j:])
                if m:
                    heredocs.append((m.group(3), m.group(1) == "-"))
                    buf.append("_" * len(m.group(0)))
                    j += len(m.group(0))
                    continue
            buf.append(c if not stack else "_")
            j += 1
        out.append("".join(buf))
        i += 1
        for delim, strip_tabs in heredocs:
            while i < len(lines):
                body = lines[i].lstrip("\t") if strip_tabs else lines[i]
                out.append("")
                i += 1
                if body == delim:
                    break
        heredocs = []
    return out


def check_trap_exec(files: dict) -> list:
    """`files`: repository path -> text of a `.sh` file. Top-level `trap ... EXIT` plus a
    top-level `exec <program>` in the same file is an error."""
    errs = []
    for path, text in sorted(files.items()):
        code = _sh_top_level_lines(text)
        trap_at = next((k for k, l in enumerate(code, 1) if TRAP_EXIT_RE.search(l)), 0)
        if not trap_at:
            continue
        for k, l in enumerate(code, 1):
            for m in SH_EXEC_RE.finditer(l):
                if not re.match(r"\d*[<>]", m.group(1)):  # `exec 3<> f`, `exec >log`: no new program
                    errs.append(
                        f"[trap-exec] {path}:{k}: `exec` replaces the shell, so the `trap ... EXIT` at line "
                        f"{trap_at} never runs (temp dir leaked, heredoc writer left unreaped); drop the `exec`"
                    )
    return errs


def trap_exec_self_test() -> list:
    good = {
        "tests/e2e/wrap/run_e2e.sh": (
            "TMP_DIR=$(mktemp -d)\ntrap 'rm -rf \"$TMP_DIR\"' EXIT\n"
            "cat > \"$TMP_DIR/cc\" <<EOF\n#!/bin/sh\nexec python3 - \"$CC\" \"\\$@\" <<'PYW'\nimport os\nPYW\nEOF\n"
            "cat > \"$TMP_DIR/ld\" <<'EOF'\nexec \"$REAL_LD\" \"$@\"\nEOF\n"
            "\tcat <<-EOF\n\texec x\n\tEOF\n"
            "exec 3<> \"$TMP_DIR/fifo\"\nexec >\"$TMP_DIR/log\" 2>&1\n"
            "( exec \"$BIN\" > out ) 2> /dev/null\n"
            "sh -c 'echo $$; exec sleep 1'\nline=$(\"$M\" exec 0 1 -- x)\n\"$M\" exec 0 1\n"
            "X=\"$(cd a; exec b)\"\n# exec python3 - <<'PYEOF'\npython3 - \"$TMP_DIR\" <<'PYEOF'\nexec(code)\nPYEOF\n"
        ),
        "scripts/no-trap.sh": "set -eu\nexec python3 - \"$@\" <<'PYEOF'\nprint(1)\nPYEOF\n",
        "scripts/trap-in-string.sh": "echo \"trap 'x' EXIT\"\nexec python3 -c 'pass'\n",
    }
    bad = {
        "exec python3 heredoc": ("tests/e2e/x/run_e2e.sh", "TMP_DIR=$(mktemp -d)\ntrap 'rm -rf \"$TMP_DIR\"' EXIT\n\nexec python3 - \"$TMP_DIR\" <<'PYEOF'\nprint(1)\nPYEOF\n"),
        "exec python3 -c multi-line": ("scripts/x.sh", "trap cleanup EXIT INT TERM\nexec python3 -c '\nimport os\n' \"$@\"\n"),
        "then exec": ("scripts/x.sh", "trap 'rm -f \"$f\"' 0\nif [ -n \"$X\" ]; then exec \"$X\" \"$@\"; fi\n"),
        "exec after heredoc": ("scripts/x.sh", "trap 'x' EXIT\ncat > f <<'EOF'\nexec y\nEOF\nexec \"$CC\" \"$@\"\n"),
        "|| exec": ("tests/x.sh", "  trap \"rm -rf $d\" EXIT\ntest -x a || exec b\n"),
    }
    errs = []
    if check_trap_exec(good):
        errs.append(f"trap exec self-test: false positive: {check_trap_exec(good)}")
    for label, (path, text) in bad.items():
        if not any("[trap-exec]" in e for e in check_trap_exec({path: text})):
            errs.append(f"trap exec self-test: not caught: {label}")
    return errs


# 18. A shell function called with `VAR=val func` in the script's own shell: in POSIX
# mode (macOS `/bin/sh` is bash 3.2 in POSIX mode) the assignment stays set after the
# function returns, so every later command of the script silently runs with it.
# Assignments before an external program (`VAR=1 "$PIONC" ...`), inside a `( ... )`
# subshell, a command substitution, a string, a comment or a heredoc are not the leak.
_SH_ASSIGN_CMD_POS = r"(?:^|[;&|{}()!]|\b(?:if|then|elif|else|do|while|until)\b)\s*"
SH_FUNC_DEF_RE = re.compile(
    r"(?:^|[;&|{}]|\b(?:then|do|else)\b)\s*(?:function\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:\(\s*\))?|([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*\))"
)
SH_ENV_CALL_RE = re.compile(
    _SH_ASSIGN_CMD_POS + r"((?:[A-Za-z_][A-Za-z0-9_]*=[^\s;&|()]*\s+)+)([A-Za-z_][A-Za-z0-9_]*)(?=[\s;&|)]|$)"
)


def _sh_subshell_mask(code: list) -> list:
    """For each top-level line, a bool per column: inside a `( ... )` subshell (the
    parentheses of `f()` and of `case` patterns are not one)."""
    masks = []
    stack = []  # "sub", "paren" or "case"
    for line in code:
        mask = [False] * len(line)
        j = 0
        n = len(line)
        while j < n:
            c = line[j]
            m = re.match(r"(case|esac)\b", line[j:]) if (j == 0 or not (line[j - 1].isalnum() or line[j - 1] in "_$-./")) else None
            if m:
                if m.group(1) == "case":
                    stack.append("case")
                else:
                    while stack and stack[-1] != "case":
                        stack.pop()
                    if stack:
                        stack.pop()
                j += len(m.group(0))
                continue
            if c == "(":
                before = line[:j].rstrip()
                cmd_pos = before == "" or before[-1] in ";&|{(!" or re.search(r"\b(?:if|then|elif|else|do|while|until)$", before)
                stack.append("sub" if cmd_pos else "paren")
            elif c == ")":
                if stack and stack[-1] in ("sub", "paren"):
                    stack.pop()
                # else: the `)` ending a `case` pattern
            mask[j] = "sub" in stack
            j += 1
        masks.append(mask)
    return masks


def check_sh_func_env_leak(files: dict) -> list:
    """`files`: repository path -> text of a `.sh` file. `VAR=val func` in the script's own
    shell, where `func` is a shell function defined in the same file, is an error."""
    errs = []
    for path, text in sorted(files.items()):
        code = [re.sub(r"\$\{[^}]*\}", lambda m: "_" * len(m.group(0)), l) for l in _sh_top_level_lines(text)]
        funcs = set()
        for l in code:
            for m in SH_FUNC_DEF_RE.finditer(l):
                funcs.add(m.group(1) or m.group(2))
        if not funcs:
            continue
        masks = _sh_subshell_mask(code)
        for k, l in enumerate(code, 1):
            for m in SH_ENV_CALL_RE.finditer(l):
                name = m.group(2)
                if name not in funcs or masks[k - 1][m.start(1)]:
                    continue
                pre = " ".join(a.split("=", 1)[0] + "=..." for a in m.group(1).split())
                errs.append(
                    f"[sh-func-env-leak] {path}:{k}: `{pre} {name}` calls shell function `{name}` with an "
                    f"assignment prefix, which POSIX sh (macOS /bin/sh) keeps set after `{name}` returns; write "
                    f"`(export {pre}; {name} ...)`, pass it to the external command inside `{name}`, "
                    f"or `{name} env {pre} cmd ...` when `{name}` runs its arguments"
                )
    return errs


def sh_func_env_leak_self_test() -> list:
    defs = "foo() {\n  \"$@\"\n}\nfunction bar {\n  :\n}\n"
    good = {
        "tests/e2e/ok/run_e2e.sh": (
            defs
            + "VAR=1 \"$PIONC\" build x\nVAR=1 cc -o a b\n(export VAR=1; foo)\n(VAR=1 foo)\n( cd d; VAR=1 foo a )\n"
            + "(\n  VAR=1 foo\n  VAR=2 bar\n)\nfoo env VAR=1 bar\nVAR=1\nA=1 B=2\nX=$(VAR=1 foo)\nY=`VAR=1 foo`\n"
            + "echo VAR=1 foo\necho \"VAR=1 foo\"\nsh -c 'VAR=1 foo'\n# VAR=1 foo\n"
            + "cat > f <<EOF\nVAR=1 foo\nEOF\ncat <<'EOF'\nVAR=1 bar\nEOF\n"
            + "case $x in\n  a) foo ;;\n  (b) bar ;;\nesac\nfoobar=1 food\nVAR=1 foox\n"
            + "if [ \"$a\" != b ]; then foo; fi\n"
        ),
        "scripts/no-funcs.sh": "VAR=1 foo\nA=1 bar arg\n",
    }
    bad = {
        "single var": "VAR=1 foo\n",
        "multi var": "A=1 B=\"x y\" foo arg\n",
        "if": "if VAR=1 foo; then :; fi\n",
        "&&": "ok && VAR=1 foo\n",
        "||": "ok || VAR=1 foo x\n",
        "!": "! VAR=1 foo\n",
        "{ group }": "{ VAR=1 bar; }\n",
        "after subshell": "(cd d)\nVAR=\"$X\" foo\n",
        "case arm": "case $x in\n  a) VAR=1 foo ;;\nesac\n",
        "after case": "case $x in\n  a) : ;;\nesac\nVAR=${Y:-a b} foo\n",
        "function keyword": "VAR=1 bar\n",
    }
    errs = []
    got = check_sh_func_env_leak(good)
    if got:
        errs.append(f"sh func env leak self-test: false positive: {got}")
    for label, text in bad.items():
        for order, src in (("defined before", defs + text), ("defined after", text + defs)):
            if not any("[sh-func-env-leak]" in e for e in check_sh_func_env_leak({"tests/x.sh": src})):
                errs.append(f"sh func env leak self-test: not caught: {label} ({order})")
    return errs


def _is_loc_budgeted_pion(sub: str, fname: str) -> bool:
    """Whether non-test `compiler/src/{sub}/{fname}` is covered by an existing LOC budget."""
    if not fname.endswith(".pion") or fname.endswith("_test.pion"):
        return False
    if any(
        pat.split("/")[0] == sub and fnmatchcase(fname, pat.split("/")[1])
        for pat in HOTSPOT_LIMITS
    ):
        return True
    if sub == "core":
        if fname.startswith(("pir_", "qbe")):
            return True
        if fname in ("llbc.pion", "borrow_cert_bridge.pion"):
            return True
    return False


def check_ungated_new_files(
    file_locs: dict[str, int],
    present_subs: set[str],
    legacy: frozenset[str] = LEGACY_UNGATED_PION_FILES,
    max_micro_files: int = MAX_UNGATED_MICRO_FILES,
    max_micro_loc: int = MAX_UNGATED_MICRO_LOC,
) -> tuple[list[str], list[str]]:
    """Reject unregistered non-test compiler/src/{core,cli}/*.pion files over MAX_UNGATED_NEW_FILE_LOC,
    cap the total count and LOC of unregistered <= MAX_UNGATED_NEW_FILE_LOC micro-files,
    and warn on stale LEGACY_UNGATED_PION_FILES entries (deleted, shrunk, or now budgeted)."""
    errs: list[str] = []
    warns: list[str] = []
    micro_count = 0
    micro_loc = 0
    for rel, n_loc in sorted(file_locs.items()):
        sub, fname = rel.split("/", 1)
        if not fname.endswith(".pion") or fname.endswith("_test.pion"):
            continue
        if _is_loc_budgeted_pion(sub, fname) or rel in legacy:
            continue
        if n_loc > MAX_UNGATED_NEW_FILE_LOC:
            errs.append(
                f"[ungated-new-file] compiler/src/{rel} is {n_loc} non-test LOC "
                f"(limit <= {MAX_UNGATED_NEW_FILE_LOC} for unregistered files); "
                f"add it (or its family glob) to HOTSPOT_LIMITS in scripts/check-invariants.sh"
            )
        else:
            micro_count += 1
            micro_loc += n_loc
    if micro_count > max_micro_files:
        errs.append(
            f"[ungated-micro-budget] {micro_count} unregistered non-test micro-files "
            f"(<= {MAX_UNGATED_NEW_FILE_LOC} LOC) in compiler/src/{{core,cli}} "
            f"(limit <= {max_micro_files}); register the file/family in HOTSPOT_LIMITS "
            f"or fold it into an existing budgeted module instead of splitting into <= {MAX_UNGATED_NEW_FILE_LOC}-LOC micro-files"
        )
    if micro_loc > max_micro_loc:
        errs.append(
            f"[ungated-micro-budget] {micro_loc} total LOC across {micro_count} unregistered "
            f"non-test micro-files (<= {MAX_UNGATED_NEW_FILE_LOC} LOC) in compiler/src/{{core,cli}} "
            f"(limit <= {max_micro_loc}); register the file/family in HOTSPOT_LIMITS "
            f"or fold it into an existing budgeted module instead of splitting into <= {MAX_UNGATED_NEW_FILE_LOC}-LOC micro-files"
        )
    for rel in sorted(legacy):
        sub, fname = rel.split("/", 1)
        if _is_loc_budgeted_pion(sub, fname):
            warns.append(
                f"[ungated-new-file] stale LEGACY_UNGATED_PION_FILES entry compiler/src/{rel}: "
                f"already covered by a LOC budget; remove it"
            )
        elif sub in present_subs:
            if rel not in file_locs:
                warns.append(
                    f"[ungated-new-file] stale LEGACY_UNGATED_PION_FILES entry compiler/src/{rel}: "
                    f"file no longer exists; remove it"
                )
            elif file_locs[rel] <= MAX_UNGATED_NEW_FILE_LOC:
                warns.append(
                    f"[ungated-new-file] stale LEGACY_UNGATED_PION_FILES entry compiler/src/{rel}: "
                    f"now {file_locs[rel]} LOC (<= {MAX_UNGATED_NEW_FILE_LOC}); remove it"
                )
    return errs, warns


def ungated_new_files_self_test() -> list[str]:
    errs: list[str] = []
    legacy = frozenset({
        "core/old_big.pion",
        "cli/old_gone.pion",
        "core/old_shrunk.pion",
        "core/pir_old.pion",
        "cli/unit_recs.pion",
    })
    locs = {
        "core/old_big.pion": 250,
        "core/old_shrunk.pion": 200,
        "core/pir_old.pion": 250,
        "cli/unit_recs.pion": 251,
        "core/new_ok.pion": 200,
        "cli/new_ok.pion": 200,
        "core/new_big.pion": 201,
        "cli/new_big.pion": 201,
        "core/new_big_test.pion": 500,
        "cli/new_big_test.pion": 500,
        "core/pir_extra.pion": 250,
        "core/qbe_extra.pion": 250,
        "core/llbc.pion": 500,
        "core/borrow_cert_bridge.pion": 500,
        "core/region_repeat.pion": 383,
    }
    got_errs, got_warns = check_ungated_new_files(locs, {"cli", "core"}, legacy=legacy)
    want_errs = {"compiler/src/cli/new_big.pion", "compiler/src/core/new_big.pion"}
    got_err_rels = {
        e.split()[1] for e in got_errs if e.startswith("[ungated-new-file] ")
    }
    if len(got_errs) != 2 or got_err_rels != want_errs:
        errs.append(f"ungated new files self-test: unexpected errors: {got_errs}")
    want_warns = (
        "compiler/src/cli/old_gone.pion: file no longer exists",
        "compiler/src/cli/unit_recs.pion: already covered by a LOC budget",
        "compiler/src/core/old_shrunk.pion: now 200 LOC",
        "compiler/src/core/pir_old.pion: already covered by a LOC budget",
    )
    if len(got_warns) != len(want_warns) or any(not any(w in gw for gw in got_warns) for w in want_warns):
        errs.append(f"ungated new files self-test: unexpected stale warnings: {got_warns}")

    # Micro-file aggregate budget boundary checks:
    # Only unregistered non-test <= MAX_UNGATED_NEW_FILE_LOC files count.
    micro_legacy = frozenset({"core/old_micro.pion", "cli/old_big.pion"})
    micro_locs = {
        "core/m1.pion": 150,
        "cli/m2.pion": 200,
        # Excluded: > MAX_UNGATED_NEW_FILE_LOC (handled by [ungated-new-file])
        "core/over_new.pion": 201,
        # Excluded: *_test.pion
        "core/m_test.pion": 180,
        "cli/m_test.pion": 180,
        # Excluded: covered by HOTSPOT_LIMITS / pir_* / qbe* / llbc / borrow_cert_bridge
        "core/region_micro.pion": 120,
        "cli/unit_recs.pion": 120,
        "core/pir_micro.pion": 120,
        "core/qbe_micro.pion": 120,
        "core/llbc.pion": 120,
        "core/borrow_cert_bridge.pion": 120,
        # Excluded: legacy
        "core/old_micro.pion": 120,
        "cli/old_big.pion": 250,
    }
    # Exact boundary: 2 micro-files, 350 LOC -> 0 [ungated-micro-budget] errors, 0 micro warnings.
    m_errs, m_warns = check_ungated_new_files(
        micro_locs, {"cli", "core"}, legacy=micro_legacy, max_micro_files=2, max_micro_loc=350
    )
    if any(e.startswith("[ungated-micro-budget]") for e in m_errs):
        errs.append(f"ungated micro budget self-test: exact boundary failed: {m_errs}")
    if any("[ungated-micro-budget]" in w for w in m_warns):
        errs.append(f"ungated micro budget self-test: unexpected micro warning at boundary: {m_warns}")

    # +1 micro-file (count=3 > 2, loc=351 <= 400) -> count error only.
    m_plus_file = dict(micro_locs, **{"core/m3.pion": 1})
    m_errs, _ = check_ungated_new_files(
        m_plus_file, {"cli", "core"}, legacy=micro_legacy, max_micro_files=2, max_micro_loc=400
    )
    mb = [e for e in m_errs if e.startswith("[ungated-micro-budget]")]
    if len(mb) != 1 or "3 unregistered non-test micro-files" not in mb[0] or "limit <= 2" not in mb[0]:
        errs.append(f"ungated micro budget self-test: +1 file case unexpected errors: {m_errs}")

    # Count within limit, +1 LOC (count=2 <= 2, loc=351 > 350) -> LOC error only.
    m_plus_loc = dict(micro_locs, **{"core/m1.pion": 151})
    m_errs, _ = check_ungated_new_files(
        m_plus_loc, {"cli", "core"}, legacy=micro_legacy, max_micro_files=2, max_micro_loc=350
    )
    mb = [e for e in m_errs if e.startswith("[ungated-micro-budget]")]
    if len(mb) != 1 or "351 total LOC" not in mb[0] or "limit <= 350" not in mb[0]:
        errs.append(f"ungated micro budget self-test: +1 LOC case unexpected errors: {m_errs}")

    # Both exceeded (count=3 > 2, loc=351 > 350) -> both errors.
    m_errs, _ = check_ungated_new_files(
        m_plus_file, {"cli", "core"}, legacy=micro_legacy, max_micro_files=2, max_micro_loc=350
    )
    mb = [e for e in m_errs if e.startswith("[ungated-micro-budget]")]
    if len(mb) != 2:
        errs.append(f"ungated micro budget self-test: both-exceeded case unexpected errors: {m_errs}")
    return errs


def check_repo(repo_root: str, out_dir: str = "", warnings: list[str] | None = None, notes: list[str] | None = None) -> list[str]:
    errors: list[str] = []
    if warnings is None:
        warnings = []
    if notes is None:
        notes = []

    # 1. Pure-Pion compiler source tree: no MoonBit/Rust/LLVM files or refs.
    comp_dir = os.path.join(repo_root, "compiler", "src")
    hotspot_loc = dict.fromkeys(HOTSPOT_LIMITS, 0)
    seen_comp_pion: dict[str, int] = {}
    comp_pion_texts: dict[str, str] = {}
    present_comp_subs = {sub for sub in ("cli", "core") if os.path.isdir(os.path.join(comp_dir, sub))}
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
                joined_text = "".join(lines)
                if not is_test_file:
                    comp_pion_texts[os.path.relpath(full, comp_dir).replace(os.sep, "/")] = joined_text
                    for sub in present_comp_subs:
                        if dirpath == os.path.join(comp_dir, sub):
                            seen_comp_pion[f"{sub}/{fname}"] = len(lines)
                            break
                    for pattern in HOTSPOT_LIMITS:
                        directory, glob = pattern.split("/")
                        if dirpath == os.path.join(comp_dir, directory) and fnmatchcase(fname, glob):
                            hotspot_loc[pattern] += len(lines)
                errors.extend(check_ss_names(rel, joined_text))
                if dirpath == os.path.join(comp_dir, "core"):
                    errors.extend(check_index_writes(fname, joined_text))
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

    for pattern, limit in HOTSPOT_LIMITS.items():
        val = hotspot_loc[pattern]
        label = f"[loc-budget] compiler/src/{pattern}"
        _check_loc_budget(label, val, limit, f"{label} is {val} non-test LOC (limit <= {limit})", errors, warnings)

    ungated_errs, ungated_warns = check_ungated_new_files(seen_comp_pion, present_comp_subs)
    errors.extend(ungated_errs)
    warnings.extend(ungated_warns)
    errors.extend(check_pion_builtin_lits(comp_pion_texts))

    # 1b. Bounded std/tls/csrc/tls_macos.c LOC ceiling.
    tls_macos_p = os.path.join(repo_root, "std", "tls", "csrc", "tls_macos.c")
    if os.path.isfile(tls_macos_p):
        with open(tls_macos_p, "r", encoding="utf-8", errors="replace") as f:
            tls_macos_loc = sum(1 for _ in f)
        label = "[loc-budget] std/tls/csrc/tls_macos.c"
        _check_loc_budget(
            label,
            tls_macos_loc,
            MAX_TLS_MACOS_LOC,
            f"{label} is {tls_macos_loc} LOC (limit <= {MAX_TLS_MACOS_LOC})",
            errors,
            warnings,
        )

    # 2. vendor/qbe constitution guard: no auto-vectorization / wide vector regclass / LLVM,
    # plus total vendor/qbe/**/*.{c,h}, vendor/qbe/spill.c and vendor/qbe/postopt.c LOC ceilings.
    qbe_dir = os.path.join(repo_root, "vendor", "qbe")
    if os.path.isdir(qbe_dir):
        qbe_total_loc = 0
        qbe_spill_loc = 0
        qbe_postopt_loc = 0
        for dirpath, _dirnames, filenames in os.walk(qbe_dir):
            for fname in sorted(filenames):
                if not (fname.endswith(".c") or fname.endswith(".h")):
                    continue
                full = os.path.join(dirpath, fname)
                rel = os.path.relpath(full, repo_root).replace(os.sep, "/")
                with open(full, "r", encoding="utf-8", errors="replace") as f:
                    n_loc = 0
                    for idx, line in enumerate(f, start=1):
                        n_loc = idx
                        if BANNED_QBE_RE.search(line):
                            errors.append(f"[qbe-simplicity] banned backend symbol at {rel}:{idx}: {line.strip()}")
                qbe_total_loc += n_loc
                if rel == "vendor/qbe/spill.c":
                    qbe_spill_loc = n_loc
                if rel == "vendor/qbe/postopt.c":
                    qbe_postopt_loc = n_loc
        _check_loc_budget(
            "[qbe-budget] total vendor/qbe/*.{c,h}",
            qbe_total_loc,
            MAX_QBE_TOTAL_LOC,
            f"[qbe-budget] total vendor/qbe/*.{{c,h}} LOC is {qbe_total_loc} (limit <= {MAX_QBE_TOTAL_LOC})",
            errors,
            warnings,
        )
        _check_loc_budget(
            "[qbe-budget] vendor/qbe/spill.c",
            qbe_spill_loc,
            MAX_QBE_SPILL_LOC,
            f"[qbe-budget] vendor/qbe/spill.c is {qbe_spill_loc} LOC (limit <= {MAX_QBE_SPILL_LOC})",
            errors,
            warnings,
        )
        _check_loc_budget(
            "[qbe-budget] vendor/qbe/postopt.c",
            qbe_postopt_loc,
            MAX_QBE_POSTOPT_LOC,
            f"[qbe-budget] vendor/qbe/postopt.c is {qbe_postopt_loc} LOC (limit <= {MAX_QBE_POSTOPT_LOC})",
            errors,
            warnings,
        )

    # 3. Runtime layering guard: compiler-only helpers belong in runtime/pion_cli.c, never pion_rt.c.
    # Also forbid <sys/random.h> / getrandom() (GLIBC_2.25) so linux-gnu.2.17 stays linkable.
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
                if re.search(r"<\s*sys/random\.h\s*>|\bgetrandom\s*\(", line):
                    errors.append(
                        f"[rt-glibc217] <sys/random.h> / getrandom() in runtime/pion_rt.c:{idx} requires GLIBC_2.25; use syscall(SYS_getrandom, ...): {line.strip()}"
                    )

    # 3b. Lean concurrency guard: no process-global `initialize ... IO.Ref` under `lean/`.
    lean_dir = os.path.join(repo_root, "lean")
    if os.path.isdir(lean_dir):
        for dirpath, _dirnames, filenames in os.walk(lean_dir):
            if ".lake" in dirpath.split(os.sep) or ".deps" in dirpath.split(os.sep):
                continue
            for fname in sorted(filenames):
                if not fname.endswith(".lean"):
                    continue
                full = os.path.join(dirpath, fname)
                rel = os.path.relpath(full, repo_root).replace(os.sep, "/")
                with open(full, "r", encoding="utf-8", errors="replace") as f:
                    for idx, line in enumerate(f, start=1):
                        if line.lstrip().startswith("--"):
                            continue
                        if BANNED_LEAN_GLOBAL_IOREF_RE.search(line):
                            errors.append(
                                f"[lean-no-global-ioref] forbidden global IO.Ref initializer in "
                                f"{rel}:{idx}: {line.strip()}"
                            )

    # 4. Optional built artifact size checks (fail-closed if expected artifacts are missing).
    if out_dir:
        # The runtime is gated on its code + read-only data by
        # scripts/build-runtime.sh (benchmarks/example-size.tsv), not here.
        rt_lib = os.path.join(out_dir, "libpionrt.a")
        if not os.path.isfile(rt_lib):
            errors.append(f"[size-budget] required artifact missing: {rt_lib}")
        found_compiler = False
        for cand in ("pionc", "pionc2", "pionc_linux", "pionc_stage4"):
            p = os.path.join(out_dir, cand)
            if os.path.isfile(p):
                found_compiler = True
                sz = os.path.getsize(p)
                left = MAX_PIONC_BYTES - sz
                notes.append(
                    f"[size-budget] {cand}: {sz} bytes, limit < {MAX_PIONC_BYTES}, "
                    f"headroom {left} bytes ({left / MAX_PIONC_BYTES:.1%})"
                )
                _check_loc_budget(
                    f"[size-budget] {p}",
                    sz,
                    MAX_PIONC_BYTES,
                    f"[size-budget] {p} is {sz} bytes (limit < {MAX_PIONC_BYTES} bytes)",
                    errors,
                    warnings,
                    strict_lt=True,
                    low_headroom=LOW_PIONC_HEADROOM_WARN,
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
                if fname == "pir_qbe.pion":
                    _check_loc_budget(
                        "[pir-budget] compiler/src/core/pir_qbe.pion",
                        n_loc,
                        MAX_PIR_QBE_LOC,
                        f"[pir-budget] compiler/src/core/pir_qbe.pion is {n_loc} LOC (limit < {MAX_PIR_QBE_LOC})",
                        errors,
                        warnings,
                        strict_lt=True,
                    )
        _check_loc_budget(
            "[pir-budget] total non-test pir_*.pion",
            pir_total_loc,
            MAX_PIR_TOTAL_LOC,
            f"[pir-budget] total non-test pir_*.pion LOC is {pir_total_loc} (limit <= {MAX_PIR_TOTAL_LOC})",
            errors,
            warnings,
        )
        if pir_tree_fns > MAX_PIR_TREE_FNS:
            errors.append(
                f"[pir-budget] LBlock/LStmt/LExpr fns in pir_*.pion is {pir_tree_fns} (limit <= {MAX_PIR_TREE_FNS})"
            )
        # The borrow certificate bridge only projects PIR into the certificate kernel: it never
        # emits QBE and never consults the `#feff` permission verdicts (its trust boundary).
        bridge_p = os.path.join(core_dir, "borrow_cert_bridge.pion")
        if os.path.isfile(bridge_p):
            with open(bridge_p, "r", encoding="utf-8", errors="replace") as f:
                bridge_src = f.read()
            bridge_loc = len(bridge_src.splitlines())
            _check_loc_budget(
                "[borrow-cert-boundary] compiler/src/core/borrow_cert_bridge.pion",
                bridge_loc,
                MAX_BORROW_CERT_BRIDGE_LOC,
                f"[borrow-cert-boundary] compiler/src/core/borrow_cert_bridge.pion is {bridge_loc} LOC (limit <= {MAX_BORROW_CERT_BRIDGE_LOC})",
                errors,
                warnings,
            )
            # Comments, `#|` lines and string / char literals are blanked (line numbers kept).
            bridge_code = _pion_code_only(bridge_src)
            for rx, what in (
                (BORROW_CERT_BRIDGE_EMIT_FN_RE, "emitter fn in the certificate bridge; move codegen to pir_*.pion"),
                (BORROW_CERT_BRIDGE_EMIT_CALL_RE, "QBE/PIR emitter call in the certificate bridge; move codegen to pir_*.pion"),
                (BORROW_CERT_BRIDGE_FEFF_RE, "`#feff` verdict (pir_fn_no_arr_mut_vis / pir_loop_citem_ro / sig_feff_* / no_arr_mut_cache) used in the certificate bridge"),
            ):
                for m in rx.finditer(bridge_code):
                    errors.append(f"[borrow-cert-boundary] borrow_cert_bridge.pion:{bridge_code.count(chr(10), 0, m.start()) + 1}: {what}")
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
            _check_loc_budget(
                "[pir-budget] compiler/src/core/llbc.pion",
                llbc_loc,
                MAX_LLBC_LOC,
                f"[pir-budget] compiler/src/core/llbc.pion is {llbc_loc} LOC (limit <= {MAX_LLBC_LOC})",
                errors,
                warnings,
            )
            if pir_mode_cnt > MAX_LLBC_PIR_MODE:
                errors.append(
                    f"[pir-budget] compiler/src/core/llbc.pion has {pir_mode_cnt} pir_mode refs (limit <= {MAX_LLBC_PIR_MODE})"
                )
        # `qbe.pion` is split into `qbe.pion` + `qbe_p<N>.pion` only so the parallel
        # build compiles it as several units; the ceiling covers their sum.
        qbe_loc = 0
        qbe_files = sorted(f for f in os.listdir(core_dir) if QBE_LEGACY_FILE_RE.match(f))
        for fname in qbe_files:
            with open(os.path.join(core_dir, fname), "r", encoding="utf-8", errors="replace") as f:
                qbe_loc += sum(1 for _ in f)
        _check_loc_budget(
            "[qbe-budget] compiler/src/core/qbe.pion",
            qbe_loc,
            MAX_QBE_LOC,
            f"[qbe-budget] compiler/src/core/qbe.pion is {qbe_loc} LOC summed over {', '.join(qbe_files)} (limit <= {MAX_QBE_LOC})",
            errors,
            warnings,
        )
        # The legacy ceiling above only sees qbe.pion and its qbe_p<N>.pion parts;
        # this one covers every non-test qbe*.pion, so moving code into another
        # qbe_*.pion file cannot step around the budget.
        all_qbe_loc = 0
        for fname in sorted(os.listdir(core_dir)):
            if fname.startswith("qbe") and fname.endswith(".pion") and not fname.endswith("_test.pion"):
                with open(os.path.join(core_dir, fname), "r", encoding="utf-8", errors="replace") as f:
                    all_qbe_loc += sum(1 for _ in f)
        _check_loc_budget(
            "[qbe-budget] total non-test qbe*.pion",
            all_qbe_loc,
            MAX_ALL_QBE_LOC,
            f"[qbe-budget] total non-test qbe*.pion LOC is {all_qbe_loc} (limit <= {MAX_ALL_QBE_LOC})",
            errors,
            warnings,
        )
        lint_family_loc = 0
        for fname in sorted(os.listdir(core_dir)):
            if fname.endswith(".pion") and not fname.endswith("_test.pion") and (
                fname.startswith("lint") or fname in LINT_FAMILY_EXACT
            ):
                with open(os.path.join(core_dir, fname), "r", encoding="utf-8", errors="replace") as f:
                    lint_family_loc += sum(1 for _ in f)
        _check_loc_budget(
            "[lint-budget] total non-test lint family",
            lint_family_loc,
            MAX_LINT_FAMILY_LOC,
            f"[lint-budget] total non-test core/{{lint*,strong_temp,mutex_fix,trait_call_fix}}.pion LOC is {lint_family_loc} (limit <= {MAX_LINT_FAMILY_LOC})",
            errors,
            warnings,
        )

    # 8.-10. compiler/src/cli seams of the compile-time builtins (SPEC.md §3.3, §6).
    cli_dir = os.path.join(repo_root, "compiler", "src", "cli")
    if os.path.isdir(cli_dir):
        cli_files = {}
        for fname in sorted(os.listdir(cli_dir)):
            if fname.endswith(".pion"):
                with open(os.path.join(cli_dir, fname), encoding="utf-8") as f:
                    cli_files[fname] = f.read()
        errors.extend(check_cli_seams(cli_files))

    # 11. CAS entry class: the portable tag comes only from the semantic fingerprint.
    if os.path.isdir(comp_dir):
        src_files = {}
        for sub in ("core", "cli"):
            d = os.path.join(comp_dir, sub)
            if not os.path.isdir(d):
                continue
            for fname in sorted(os.listdir(d)):
                if fname.endswith(".pion") and not fname.endswith("_test.pion"):
                    with open(os.path.join(d, fname), encoding="utf-8") as f:
                        src_files[sub + "/" + fname] = f.read()
        if "core/cas.pion" in src_files:
            errors.extend(check_cas_class(src_files))
            errors.extend(check_body_reads(src_files))

    # 12. Temporary names: one naming function.
    if os.path.isdir(comp_dir):
        cli_src = {}
        cli_d = os.path.join(comp_dir, "cli")
        if os.path.isdir(cli_d):
            for fname in sorted(os.listdir(cli_d)):
                if fname.endswith(".pion") and not fname.endswith("_test.pion"):
                    with open(os.path.join(cli_d, fname), encoding="utf-8") as f:
                        cli_src[fname] = f.read()
        errors.extend(check_tmp_names(cli_src))
        errors.extend(check_slice_emit(cli_src))

    # 13. One official build of an installed or packaged pionc.
    scan = {}
    for top in PIONC_BUILD_DIRS:
        base = os.path.join(repo_root, top)
        for dp, dns, fns in os.walk(base):
            dns[:] = [d for d in dns if d not in ("node_modules", ".git")]
            for fn in fns:
                if PIONC_BUILD_SCAN_RE.search(fn):
                    full = os.path.join(dp, fn)
                    try:
                        with open(full, encoding="utf-8") as f:
                            scan[os.path.relpath(full, repo_root).replace(os.sep, "/")] = f.read()
                    except (OSError, UnicodeDecodeError):
                        pass
    errors.extend(check_pionc_build(scan))

    # 14. Required size rows (fail-closed in a checkout that has the size check).
    size_tsv = os.path.join(repo_root, SIZE_TSV)
    if os.path.isfile(size_tsv):
        with open(size_tsv, encoding="utf-8") as f:
            errors.extend(check_size_rows(f.read()))
    elif os.path.isfile(os.path.join(repo_root, "scripts", "check-example-size.sh")):
        errors.append(f"[size-rows] {SIZE_TSV} is missing")

    # 15. No `exec` in a shell script whose `trap ... EXIT` it would skip.
    sh_files = {}
    for top in TRAP_EXEC_DIRS:
        for dp, dns, fns in os.walk(os.path.join(repo_root, top)):
            dns[:] = [d for d in dns if d not in ("node_modules", ".git")]
            for fn in fns:
                if fn.endswith(".sh"):
                    full = os.path.join(dp, fn)
                    try:
                        with open(full, encoding="utf-8") as f:
                            sh_files[os.path.relpath(full, repo_root).replace(os.sep, "/")] = f.read()
                    except (OSError, UnicodeDecodeError):
                        pass
    errors.extend(check_trap_exec(sh_files))

    # 18. No `VAR=val func` assignment prefix that outlives a shell function call.
    errors.extend(check_sh_func_env_leak(sh_files))

    # 16. ARM64 RC entry stubs: backend register set == runtime stubs.
    rc_src = {}
    for rel in (RC_STUB_EMIT, RC_STUB_RT):
        try:
            with open(os.path.join(repo_root, rel), encoding="utf-8") as f:
                rc_src[rel] = f.read()
        except (OSError, UnicodeDecodeError):
            rc_src[rel] = ""
    errors.extend(check_rc_stubs(rc_src[RC_STUB_EMIT], rc_src[RC_STUB_RT]))

    # 17. x86_64 RC entry stubs: backend register set == runtime stubs.
    try:
        with open(os.path.join(repo_root, RC_X64_EMIT), encoding="utf-8") as f:
            rc_x64_emit = f.read()
    except (OSError, UnicodeDecodeError):
        rc_x64_emit = ""
    errors.extend(check_rc_stubs_x64(rc_x64_emit, rc_src[RC_STUB_RT]))
    if "#define AMD64_RCSTUB_REGS" in rc_x64_emit:
        try:
            with open(os.path.join(repo_root, RC_X64_ALLH), encoding="utf-8") as f:
                errors.extend(check_rc_x64_order(f.read()))
        except (OSError, UnicodeDecodeError):
            errors.append(f"[rc-stubs-x64] cannot read {RC_X64_ALLH}")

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

    # 19. Every tests/e2e/*/run_e2e.sh must be wired into CI.
    errors.extend(check_orphan_e2e(repo_root))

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

        # Compiler size: headroom of exactly 1 MiB is quiet, 1 byte less warns, the limit
        # itself fails; every case prints its figures.
        pionc_f = os.path.join(tmp, "out", "pionc_linux")
        for size, n_warn, n_err, figures in (
            (9437184, 0, 0, "9437184 bytes, limit < 10485760, headroom 1048576 bytes (10.0%)"),
            (9437185, 1, 0, "9437185 bytes, limit < 10485760, headroom 1048575 bytes (10.0%)"),
            (10485759, 1, 0, "10485759 bytes, limit < 10485760, headroom 1 bytes (0.0%)"),
            (10485760, 0, 1, "10485760 bytes, limit < 10485760, headroom 0 bytes (0.0%)"),
        ):
            os.truncate(pionc_f, size)
            warns: list[str] = []
            notes: list[str] = []
            errs = check_repo(tmp, os.path.join(tmp, "out"), warnings=warns, notes=notes)
            got_warns = [w for w in warns if w.startswith("[size-budget]")]
            if (
                len(got_warns) != n_warn
                or len(errs) != n_err
                or any(f"pionc_linux is {size} bytes (limit < 10485760 bytes)" not in e for e in errs)
                or notes != [f"[size-budget] pionc_linux: {figures}"]
            ):
                print(f"FAIL self-test: pionc of {size} bytes: errs={errs} warns={got_warns} notes={notes}", file=sys.stderr)
                return 1
        os.truncate(pionc_f, 100000)

        # Exercise both split files and test exclusions at the family limits.
        os.makedirs(os.path.join(tmp, "compiler", "src", "cli"), exist_ok=True)
        for pattern, files in (
            ("cli/libsystem_stub.pion", {"cli/libsystem_stub.pion": 350}),
            ("cli/unit_recs.pion", {"cli/unit_recs.pion": 300}),
            ("cli/ws_dag*.pion", {"cli/ws_dag.pion": 8000, "cli/ws_dag_p2.pion": 210, "cli/ws_dag_test.pion": 1}),
            ("core/agg_fresh*.pion", {"core/agg_fresh.pion": 800, "core/agg_fresh_p2.pion": 120, "core/agg_fresh_test.pion": 1}),
            ("core/builtin_attrs.pion", {"core/builtin_attrs.pion": 220}),
            ("core/fn_facts*.pion", {"core/fn_facts.pion": 700, "core/fn_facts_p2.pion": 120, "core/fn_facts_test.pion": 1}),
            ("core/lint.pion", {"core/lint.pion": 6255}),
            ("core/owner_names.pion", {"core/owner_names.pion": 280}),
            ("core/region_repeat.pion", {"core/region_repeat.pion": 350}),
            ("core/region*.pion", {
                "core/region_builtin.pion": 146,
                "core/region_call.pion": 797,
                "core/region_cert_core.pion": 35,
                "core/region_closure.pion": 294,
                "core/region_repeat.pion": 228,
                "core/region_repeat_test.pion": 500,
            }),
            ("core/init_*.pion", {"core/init_names.pion": 3400, "core/init_extra.pion": 100, "core/init_order_test.pion": 1}),
            ("core/sig_p2.pion", {"core/sig_p2.pion": 7500}),
            ("core/sig_p3.pion", {"core/sig_p3.pion": 520}),
            ("core/sig*.pion", {"core/sig.pion": 1100, "core/sig_p2.pion": 7400, "core/sig_p3.pion": 500,
                                "core/sig_extra.pion": 150, "core/sig_test.pion": 1}),
            ("core/types*.pion", {"core/types.pion": 30000, "core/types_p2.pion": 20000, "core/types_test.pion": 1}),
            ("core/ty_summary.pion", {"core/ty_summary.pion": 970}),
            ("core/weak*.pion", {"core/weak.pion": 3000, "core/weak_p2.pion": 400, "core/weak_test.pion": 1}),
        ):
            paths = []
            for name, count in files.items():
                path = os.path.join(tmp, "compiler", "src", name)
                paths.append(path)
                with open(path, "w") as f:
                    f.write("\n" * count)
            for extra in (0, 1):
                if extra:
                    with open(paths[0], "a") as f:
                        f.write("\n")
                got = [e for e in check_repo(tmp) if e.startswith("[loc-budget]")]
                expected = f"[loc-budget] compiler/src/{pattern} is "
                if len(got) != extra or (extra and not got[0].startswith(expected)):
                    print(f"FAIL self-test: {pattern} at limit + {extra}: {got}", file=sys.stderr)
                    return 1
            for path in paths:
                os.remove(path)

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

        # Case 5: a large libpionrt.a passes (the archive is not gated: example-size.tsv
        # gates the runtime object's code + read-only data); a missing one fails closed.
        with open(os.path.join(tmp, "out", "libpionrt.a"), "wb") as f:
            f.write(b"\0" * 200000)
        if any("[size-budget]" in e for e in check_repo(tmp, os.path.join(tmp, "out"))):
            print("FAIL self-test: gated the archive size of libpionrt.a", file=sys.stderr)
            return 1
        os.unlink(os.path.join(tmp, "out", "libpionrt.a"))
        if not any("required artifact missing" in e for e in check_repo(tmp, os.path.join(tmp, "out"))):
            print("FAIL self-test: failed to catch a missing libpionrt.a", file=sys.stderr)
            return 1

        # Case 6: missing compiler binary in --out-dir must fail closed.
        os.unlink(os.path.join(tmp, "out", "pionc_linux"))
        errs = check_repo(tmp, os.path.join(tmp, "out"))
        if not any("no compiler binary found" in e for e in errs):
            print("FAIL self-test: failed to catch missing compiler binary", file=sys.stderr)
            return 1

        # Case 7: LBlock/LStmt/LExpr fn count boundary in pir_*.pion (MAX_PIR_TREE_FNS pass, +1 fail).
        pir_test_f = os.path.join(tmp, "compiler", "src", "core", "pir_synth.pion")
        with open(pir_test_f, "w") as f:
            for k in range(MAX_PIR_TREE_FNS):
                f.write(f"fn pir_s_{k}(b : LBlock) -> LBlock {{ b }}\n")
        errs = check_repo(tmp)
        if any("LBlock/LStmt/LExpr fns" in e for e in errs):
            print(f"FAIL self-test: rejected exact {MAX_PIR_TREE_FNS} LBlock fns", file=sys.stderr)
            return 1
        with open(pir_test_f, "a") as f:
            f.write("fn pir_s_overflow(b : LBlock) -> LBlock { b }\n")
        errs = check_repo(tmp)
        if not any("LBlock/LStmt/LExpr fns" in e for e in errs):
            print(f"FAIL self-test: failed to catch {MAX_PIR_TREE_FNS + 1} LBlock fns", file=sys.stderr)
            return 1

        # Case 8: qbe.pion LOC ceiling (MAX_QBE_LOC pass, MAX_QBE_LOC + 1 fail).
        qbe_test_f = os.path.join(tmp, "compiler", "src", "core", "qbe.pion")
        with open(qbe_test_f, "w") as f:
            f.write("\n" * (MAX_QBE_LOC + 1))
        errs = check_repo(tmp)
        if not any("qbe.pion is" in e for e in errs):
            print("FAIL self-test: failed to catch qbe.pion LOC overflow", file=sys.stderr)
            return 1
        # Case 8b: the ceiling covers the sum of qbe.pion and its split parts.
        qbe_p2_f = os.path.join(tmp, "compiler", "src", "core", "qbe_p2.pion")
        with open(qbe_test_f, "w") as f:
            f.write("\n" * (MAX_QBE_LOC // 2))
        with open(qbe_p2_f, "w") as f:
            f.write("\n" * (MAX_QBE_LOC - MAX_QBE_LOC // 2))
        errs = check_repo(tmp)
        if any("qbe.pion is" in e for e in errs):
            print("FAIL self-test: rejected split qbe.pion at exactly MAX_QBE_LOC", file=sys.stderr)
            return 1
        with open(qbe_p2_f, "a") as f:
            f.write("\n")
        errs = check_repo(tmp)
        if not any("qbe.pion is" in e for e in errs):
            print("FAIL self-test: failed to catch split qbe.pion LOC overflow", file=sys.stderr)
            return 1
        os.remove(qbe_p2_f)
        # Case 8c: every non-test qbe*.pion counts toward MAX_ALL_QBE_LOC, even
        # with qbe.pion itself under MAX_QBE_LOC; *_test.pion files do not count.
        qbe_mono_f = os.path.join(tmp, "compiler", "src", "core", "qbe_mono.pion")
        qbe_foo_test_f = os.path.join(tmp, "compiler", "src", "core", "qbe_foo_test.pion")
        with open(qbe_test_f, "w") as f:
            f.write("\n" * MAX_QBE_LOC)
        with open(qbe_mono_f, "w") as f:
            f.write("\n" * (MAX_ALL_QBE_LOC - MAX_QBE_LOC))
        with open(qbe_foo_test_f, "w") as f:
            f.write("\n" * 100)
        errs = check_repo(tmp)
        if any("total non-test qbe*.pion" in e for e in errs) or any("qbe.pion is" in e for e in errs):
            print("FAIL self-test: rejected non-test qbe*.pion at exactly MAX_ALL_QBE_LOC", file=sys.stderr)
            return 1
        with open(qbe_mono_f, "a") as f:
            f.write("\n")
        errs = check_repo(tmp)
        if not any("[qbe-budget] total non-test qbe*.pion" in e for e in errs):
            print("FAIL self-test: failed to catch non-test qbe*.pion LOC overflow", file=sys.stderr)
            return 1
        if any("qbe.pion is" in e for e in errs):
            print("FAIL self-test: legacy qbe.pion ceiling fired on a qbe_mono.pion overflow", file=sys.stderr)
            return 1
        os.remove(qbe_mono_f)
        os.remove(qbe_foo_test_f)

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

        # Case 10b: the borrow certificate bridge must stay a pure projection.
        bridge_f = os.path.join(tmp, "compiler", "src", "core", "borrow_cert_bridge.pion")
        ok_fn = "fn borrow_cert_ok(g : QbeGen) -> Bool {\n"
        for label, body, want in (
            ("emitter fn", "fn borrow_cert_emit_bad(pe : PirEmit) -> Unit {}\n", "emitter fn"),
            ("generic emitter fn", "fn[T] borrow_cert_emit_bad(pe : PirEmit, x : T) -> Unit {}\n", "emitter fn"),
            ("qualified emitter fn", "fn X::emit_bad(pe : PirEmit) -> Unit {}\n", "emitter fn"),
            ("postfix-generic emitter fn", "fn X::emit[T](x : T) -> Unit {}\n", "emitter fn"),
            ("multi-line emitter fn", "fn\n  borrow_cert_emit_bad(pe : PirEmit) -> Unit {}\n", "emitter fn"),
            ("qbe_emit call", ok_fn + "  qbe_emit3(g, a, b, c)\n  true\n}\n", "emitter call"),
            ("pir_emit call", ok_fn + "  pir_emit_stmt(pe, st)\n  true\n}\n", "emitter call"),
            ("pir_try_emit call", ok_fn + "  pir_try_emit_array_swap(pe, stmts, 0, 1, None, [])\n  true\n}\n", "emitter call"),
            ("pir_fn_no_arr_mut_vis", ok_fn + "  pir_fn_no_arr_mut_vis(g)\n}\n", "`#feff` verdict"),
            ("pir_loop_citem_ro", ok_fn + "  pir_loop_citem_ro(pe, k, [], [])\n}\n", "`#feff` verdict"),
            ("no_arr_mut_cache", ok_fn + "  g.no_arr_mut_cache.length() == 0\n}\n", "`#feff` verdict"),
            ("sig_feff_ read", ok_fn + "  g.sig_feff_writes.length() == 0\n}\n", "`#feff` verdict"),
            ("LOC ceiling", "\n" * (MAX_BORROW_CERT_BRIDGE_LOC + 1), "LOC (limit"),
        ):
            with open(bridge_f, "w") as f:
                f.write(body)
            got = [e for e in check_repo(tmp) if e.startswith("[borrow-cert-boundary]")]
            if not any(want in e for e in got):
                print(f"FAIL self-test: borrow cert bridge {label} not caught: {got}", file=sys.stderr)
                return 1
        for label, body in (
            ("comments, #| and literals",
             "// fn borrow_cert_emit_doc mentions pir_fn_no_arr_mut_vis / sig_feff_ in a comment\n"
             + ok_fn + "  #| pir_fn_no_arr_mut_vis\n  let s = \"sig_feff_doc\"\n  true // no_arr_mut_cache\n}\n"),
            ("LOC at the ceiling", "\n" * MAX_BORROW_CERT_BRIDGE_LOC),
        ):
            with open(bridge_f, "w") as f:
                f.write(body)
            got = [e for e in check_repo(tmp) if e.startswith("[borrow-cert-boundary]")]
            if got:
                print(f"FAIL self-test: borrow cert bridge false positive ({label}): {got}", file=sys.stderr)
                return 1
        os.remove(bridge_f)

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

        # Case 12: vendor/qbe/spill.c and total vendor/qbe/**/*.{c,h} LOC ceilings
        # (exact limit pass, limit + 1 fail).
        qbe_spill_f = os.path.join(tmp, "vendor", "qbe", "spill.c")
        qbe_postopt_f = os.path.join(tmp, "vendor", "qbe", "postopt.c")
        with open(os.path.join(tmp, "vendor", "qbe", "rega.c"), "r") as f:
            rega_loc = sum(1 for _ in f)
        with open(qbe_spill_f, "w") as f:
            f.write("\n" * MAX_QBE_SPILL_LOC)
        errs = check_repo(tmp)
        if any("vendor/qbe/spill.c is" in e for e in errs):
            print("FAIL self-test: rejected vendor/qbe/spill.c at exactly MAX_QBE_SPILL_LOC", file=sys.stderr)
            return 1
        with open(qbe_spill_f, "a") as f:
            f.write("\n")
        errs = check_repo(tmp)
        if not any("[qbe-budget] vendor/qbe/spill.c is" in e for e in errs):
            print("FAIL self-test: failed to catch vendor/qbe/spill.c LOC overflow", file=sys.stderr)
            return 1
        # Case 13: vendor/qbe/postopt.c LOC ceiling (exact limit pass, limit + 1 fail).
        with open(qbe_postopt_f, "w") as f:
            f.write("\n" * MAX_QBE_POSTOPT_LOC)
        errs = check_repo(tmp)
        if any("vendor/qbe/postopt.c is" in e for e in errs):
            print("FAIL self-test: rejected vendor/qbe/postopt.c at exactly MAX_QBE_POSTOPT_LOC", file=sys.stderr)
            return 1
        with open(qbe_postopt_f, "a") as f:
            f.write("\n")
        errs = check_repo(tmp)
        if not any("[qbe-budget] vendor/qbe/postopt.c is" in e for e in errs):
            print("FAIL self-test: failed to catch vendor/qbe/postopt.c LOC overflow", file=sys.stderr)
            return 1
        # Total ceiling: spill.c and postopt.c stay at their own limits, the rest goes
        # into a synthetic vendor/qbe/other.c.
        qbe_other_f = os.path.join(tmp, "vendor", "qbe", "other.c")
        with open(qbe_spill_f, "w") as f:
            f.write("\n" * MAX_QBE_SPILL_LOC)
        with open(qbe_postopt_f, "w") as f:
            f.write("\n" * MAX_QBE_POSTOPT_LOC)
        with open(qbe_other_f, "w") as f:
            f.write("\n" * (MAX_QBE_TOTAL_LOC - MAX_QBE_SPILL_LOC - MAX_QBE_POSTOPT_LOC - rega_loc))
        errs = check_repo(tmp)
        if any("[qbe-budget]" in e for e in errs):
            print("FAIL self-test: rejected vendor/qbe total LOC at exactly MAX_QBE_TOTAL_LOC", file=sys.stderr)
            return 1
        with open(qbe_other_f, "a") as f:
            f.write("\n")
        errs = check_repo(tmp)
        if not any("[qbe-budget] total vendor/qbe/" in e for e in errs):
            print("FAIL self-test: failed to catch vendor/qbe total LOC overflow", file=sys.stderr)
            return 1
        os.remove(qbe_spill_f)
        os.remove(qbe_postopt_f)
        os.remove(qbe_other_f)

        # Case 14: HOTSPOT_LIMITS core/borrow*.pion boundary, split files, and _test.pion exemption.
        borrow_core_dir = os.path.join(tmp, "compiler", "src", "core")
        borrow_a_f = os.path.join(borrow_core_dir, "borrow_a.pion")
        borrow_b_f = os.path.join(borrow_core_dir, "borrow_b.pion")
        borrow_test_f = os.path.join(borrow_core_dir, "borrow_a_test.pion")
        with open(borrow_a_f, "w") as f:
            f.write("\n" * 2500)
        with open(borrow_b_f, "w") as f:
            f.write("\n" * 2250)
        with open(borrow_test_f, "w") as f:
            f.write("\n" * 500)
        errs = check_repo(tmp)
        if any("[loc-budget] compiler/src/core/borrow*.pion" in e for e in errs):
            print("FAIL self-test: rejected core/borrow*.pion at exactly 4750 non-test LOC", file=sys.stderr)
            return 1
        with open(borrow_b_f, "a") as f:
            f.write("\n")
        errs = check_repo(tmp)
        if not any("[loc-budget] compiler/src/core/borrow*.pion is 4751 non-test LOC (limit <= 4750)" in e for e in errs):
            print(f"FAIL self-test: failed to catch core/borrow*.pion 4751 LOC overflow: {errs}", file=sys.stderr)
            return 1
        # Case 15: non-fatal headroom < 250 warning (249 warns, 250 does not, neither errors).
        with open(borrow_a_f, "w") as f:
            f.write("\n" * 2250)
        with open(borrow_b_f, "w") as f:
            f.write("\n" * (4750 - 2250 - LOW_HEADROOM_WARN))
        warns: list[str] = []
        errs = check_repo(tmp, warnings=warns)
        if any("[loc-budget] compiler/src/core/borrow*.pion" in e for e in errs) or any("borrow*.pion" in w for w in warns):
            print(f"FAIL self-test: headroom == {LOW_HEADROOM_WARN} should not warn or error: errs={errs} warns={warns}", file=sys.stderr)
            return 1
        with open(borrow_b_f, "a") as f:
            f.write("\n")
        warns = []
        errs = check_repo(tmp, warnings=warns)
        if any("[loc-budget] compiler/src/core/borrow*.pion" in e for e in errs) or not any("borrow*.pion" in w and "headroom < 250" in w for w in warns):
            print(f"FAIL self-test: headroom == {LOW_HEADROOM_WARN - 1} must warn without error: errs={errs} warns={warns}", file=sys.stderr)
            return 1
        os.remove(borrow_a_f)
        os.remove(borrow_b_f)
        os.remove(borrow_test_f)

        # Case 16: HOTSPOT_LIMITS cli/ws_load*.pion and cli/native_link*.pion boundary,
        # split files, _test.pion exemption, and non-fatal headroom < 250 warning.
        cli_dir = os.path.join(tmp, "compiler", "src", "cli")
        for pat, parts, test_name, limit in (
            ("cli/ws_load*.pion", (("ws_load.pion", 9000), ("ws_load_p2.pion", 1950)), "ws_load_test.pion", 10950),
            ("cli/native_link*.pion", (("native_link.pion", 8000), ("native_link_p2.pion", 1654)), "native_link_test.pion", 9654),
        ):
            created = []
            for fname, count in parts:
                p = os.path.join(cli_dir, fname)
                with open(p, "w") as f:
                    f.write("\n" * count)
                created.append(p)
            test_p = os.path.join(cli_dir, test_name)
            with open(test_p, "w") as f:
                f.write("\n" * 500)
            created.append(test_p)
            warns = []
            errs = check_repo(tmp, warnings=warns)
            if (
                any(f"[loc-budget] compiler/src/{pat}" in e for e in errs)
                or not any(f"[loc-budget] compiler/src/{pat} headroom < {LOW_HEADROOM_WARN} ({limit} / {limit}, headroom=0)" in w for w in warns)
            ):
                print(f"FAIL self-test: {pat} at exact limit {limit} must pass with headroom=0 warning: errs={errs} warns={warns}", file=sys.stderr)
                return 1
            with open(created[1], "a") as f:
                f.write("\n")
            errs = check_repo(tmp)
            if not any(f"[loc-budget] compiler/src/{pat} is {limit + 1} non-test LOC (limit <= {limit})" in e for e in errs):
                print(f"FAIL self-test: failed to catch {pat} {limit + 1} LOC overflow: {errs}", file=sys.stderr)
                return 1
            for p in created:
                os.remove(p)

        # Case 16b: HOTSPOT_LIMITS core/mut_global*.pion boundary (single file,
        # split mut_global_part.pion merged into family budget, _test.pion exempt).
        mg_dir = os.path.join(tmp, "compiler", "src", "core")
        mg_f = os.path.join(mg_dir, "mut_global.pion")
        mg_part_f = os.path.join(mg_dir, "mut_global_part.pion")
        mg_test_f = os.path.join(mg_dir, "mut_global_test.pion")
        mg_pat = "core/mut_global*.pion"
        mg_limit = 6400
        with open(mg_f, "w") as f:
            f.write("\n" * 6130)
        with open(mg_test_f, "w") as f:
            f.write("\n" * 500)
        warns = []
        errs = check_repo(tmp, warnings=warns)
        if any(f"[loc-budget] compiler/src/{mg_pat}" in e for e in errs) or any("mut_global" in w for w in warns):
            print(f"FAIL self-test: {mg_pat} at 6130 non-test LOC (+500 test) must pass quietly: errs={errs} warns={warns}", file=sys.stderr)
            return 1
        with open(mg_f, "w") as f:
            f.write("\n" * mg_limit)
        warns = []
        errs = check_repo(tmp, warnings=warns)
        if (
            any(f"[loc-budget] compiler/src/{mg_pat}" in e for e in errs)
            or not any(f"[loc-budget] compiler/src/{mg_pat} headroom < {LOW_HEADROOM_WARN} ({mg_limit} / {mg_limit}, headroom=0)" in w for w in warns)
        ):
            print(f"FAIL self-test: single {mg_pat} at exact limit {mg_limit} must pass with headroom=0 warning: errs={errs} warns={warns}", file=sys.stderr)
            return 1
        with open(mg_f, "a") as f:
            f.write("\n")
        errs = check_repo(tmp)
        if not any(f"[loc-budget] compiler/src/{mg_pat} is {mg_limit + 1} non-test LOC (limit <= {mg_limit})" in e for e in errs):
            print(f"FAIL self-test: failed to catch single {mg_pat} {mg_limit + 1} LOC overflow: {errs}", file=sys.stderr)
            return 1
        with open(mg_f, "w") as f:
            f.write("\n" * 6000)
        with open(mg_part_f, "w") as f:
            f.write("\n" * 400)
        warns = []
        errs = check_repo(tmp, warnings=warns)
        if (
            any(f"[loc-budget] compiler/src/{mg_pat}" in e for e in errs)
            or not any(f"[loc-budget] compiler/src/{mg_pat} headroom < {LOW_HEADROOM_WARN} ({mg_limit} / {mg_limit}, headroom=0)" in w for w in warns)
        ):
            print(f"FAIL self-test: split {mg_pat} at exact limit {mg_limit} (+500 test) must pass with headroom=0 warning: errs={errs} warns={warns}", file=sys.stderr)
            return 1
        with open(mg_part_f, "a") as f:
            f.write("\n")
        errs = check_repo(tmp)
        if not any(f"[loc-budget] compiler/src/{mg_pat} is {mg_limit + 1} non-test LOC (limit <= {mg_limit})" in e for e in errs):
            print(f"FAIL self-test: failed to catch split {mg_pat} {mg_limit + 1} LOC overflow: {errs}", file=sys.stderr)
            return 1
        for p_rm in (mg_f, mg_part_f, mg_test_f):
            os.remove(p_rm)

        # Case 17: std/tls/csrc/tls_macos.c LOC ceiling (4400 pass with headroom=0 warning, 4401 fail).
        tls_dir = os.path.join(tmp, "std", "tls", "csrc")
        os.makedirs(tls_dir, exist_ok=True)
        tls_macos_f = os.path.join(tls_dir, "tls_macos.c")
        with open(tls_macos_f, "w") as f:
            f.write("\n" * MAX_TLS_MACOS_LOC)
        warns = []
        errs = check_repo(tmp, warnings=warns)
        if (
            any("[loc-budget] std/tls/csrc/tls_macos.c" in e for e in errs)
            or not any(
                f"[loc-budget] std/tls/csrc/tls_macos.c headroom < {LOW_HEADROOM_WARN} ({MAX_TLS_MACOS_LOC} / {MAX_TLS_MACOS_LOC}, headroom=0)" in w
                for w in warns
            )
        ):
            print(f"FAIL self-test: tls_macos.c at exact limit {MAX_TLS_MACOS_LOC} must pass with headroom=0 warning: errs={errs} warns={warns}", file=sys.stderr)
            return 1
        with open(tls_macos_f, "a") as f:
            f.write("\n")
        errs = check_repo(tmp)
        if not any(f"[loc-budget] std/tls/csrc/tls_macos.c is {MAX_TLS_MACOS_LOC + 1} LOC (limit <= {MAX_TLS_MACOS_LOC})" in e for e in errs):
            print(f"FAIL self-test: failed to catch tls_macos.c {MAX_TLS_MACOS_LOC + 1} LOC overflow: {errs}", file=sys.stderr)
            return 1
        os.remove(tls_macos_f)

        # Case 18: end-to-end [ungated-new-file] guard through check_repo (<= 200 pass,
        # 201 unregistered fail, *_test.pion > 200 exempt).
        for sub in ("cli", "core"):
            d = os.path.join(tmp, "compiler", "src", sub)
            ok_f = os.path.join(d, "synth_new_ok.pion")
            test_f = os.path.join(d, "synth_new_big_test.pion")
            bad_f = os.path.join(d, "synth_new_big.pion")
            with open(ok_f, "w") as f:
                f.write("\n" * MAX_UNGATED_NEW_FILE_LOC)
            with open(test_f, "w") as f:
                f.write("\n" * (MAX_UNGATED_NEW_FILE_LOC + 50))
            errs = check_repo(tmp)
            if any("[ungated-new-file]" in e for e in errs):
                print(f"FAIL self-test: {sub} 200-LOC new file or >200-LOC _test.pion rejected: {errs}", file=sys.stderr)
                return 1
            with open(bad_f, "w") as f:
                f.write("\n" * (MAX_UNGATED_NEW_FILE_LOC + 1))
            errs = check_repo(tmp)
            want = f"[ungated-new-file] compiler/src/{sub}/synth_new_big.pion is {MAX_UNGATED_NEW_FILE_LOC + 1} non-test LOC"
            if not any(want in e for e in errs):
                print(f"FAIL self-test: failed to catch {sub}/synth_new_big.pion (201 LOC): {errs}", file=sys.stderr)
                return 1
            for p in (ok_f, test_f, bad_f):
                os.remove(p)

        # Case 19: [orphan-e2e] catches unreferenced and comment-only tests/e2e/*/run_e2e.sh,
        # and accepts suites referenced by test-linux.sh, test-windows.sh, or workflows.
        e2e_base = os.path.join(tmp, "tests", "e2e")
        scripts_base = os.path.join(tmp, "scripts")
        wf_base = os.path.join(tmp, ".github", "workflows")
        os.makedirs(scripts_base, exist_ok=True)
        os.makedirs(wf_base, exist_ok=True)
        for d in ("synth_wired", "synth_win", "synth_wf", "synth_commented", "synth_orphan"):
            dd = os.path.join(e2e_base, d)
            os.makedirs(dd, exist_ok=True)
            with open(os.path.join(dd, "run_e2e.sh"), "w") as f:
                f.write("#!/bin/sh\nexit 0\n")
        tl_p = os.path.join(scripts_base, "test-linux.sh")
        tw_p = os.path.join(scripts_base, "test-windows.sh")
        wf_p = os.path.join(wf_base, "extra.yml")
        with open(tl_p, "w") as f:
            f.write(
                'PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/synth_wired/run_e2e.sh" "$PIONC"\n'
                '# sh "$ROOT_DIR/tests/e2e/synth_commented/run_e2e.sh" "$PIONC"\n'
            )
        with open(tw_p, "w") as f:
            f.write('sh "$ROOT_DIR/tests/e2e/synth_win/run_e2e.sh" "$PIONC"\n')
        with open(wf_p, "w") as f:
            f.write('      - run: sh tests/e2e/synth_wf/run_e2e.sh\n')
        got_orphan = [e for e in check_repo(tmp) if e.startswith("[orphan-e2e]")]
        if (
            len(got_orphan) != 2
            or not any("tests/e2e/synth_orphan/run_e2e.sh" in e for e in got_orphan)
            or not any("tests/e2e/synth_commented/run_e2e.sh" in e for e in got_orphan)
        ):
            print(f"FAIL self-test: orphan-e2e unexpected errors: {got_orphan}", file=sys.stderr)
            return 1
        with open(tl_p, "a") as f:
            f.write(
                'sh "$ROOT_DIR/tests/e2e/synth_orphan/run_e2e.sh" "$PIONC"\n'
                'sh "$ROOT_DIR/tests/e2e/synth_commented/run_e2e.sh" "$PIONC"\n'
            )
        got_orphan = [e for e in check_repo(tmp) if e.startswith("[orphan-e2e]")]
        if got_orphan:
            print(f"FAIL self-test: orphan-e2e false positive after wiring all suites: {got_orphan}", file=sys.stderr)
            return 1
        import shutil
        for p in (os.path.join(tmp, "tests"), scripts_base, os.path.join(tmp, ".github")):
            shutil.rmtree(p)

        # Case 20: [lean-no-global-ioref] forbids `initialize ... IO.Ref` under lean/,
        # ignoring comments and local `IO.mkRef`.
        lean_test_dir = os.path.join(tmp, "lean", "PionLean")
        os.makedirs(lean_test_dir, exist_ok=True)
        lean_test_f = os.path.join(lean_test_dir, "Synth.lean")
        with open(lean_test_f, "w") as f:
            f.write("-- initialize bad : IO.Ref Nat ← IO.mkRef 0\n")
            f.write("def okLocal : IO (IO.Ref Nat) := IO.mkRef 0\n")
        got_lean = [e for e in check_repo(tmp) if e.startswith("[lean-no-global-ioref]")]
        if got_lean:
            print(f"FAIL self-test: lean-no-global-ioref false positive: {got_lean}", file=sys.stderr)
            return 1
        with open(lean_test_f, "a") as f:
            f.write("initialize badGlobal : IO.Ref Nat ← IO.mkRef 0\n")
        got_lean = [e for e in check_repo(tmp) if e.startswith("[lean-no-global-ioref]")]
        if len(got_lean) != 1 or "lean/PionLean/Synth.lean:3" not in got_lean[0]:
            print(f"FAIL self-test: lean-no-global-ioref did not catch violation: {got_lean}", file=sys.stderr)
            return 1
        shutil.rmtree(os.path.join(tmp, "lean"))

        # Case 21: [lint-budget] total non-test lint family boundary
        # (exact limit passes with headroom=0 warning, +1 fails, _test.pion excluded).
        lf_dir = os.path.join(tmp, "compiler", "src", "core")
        lf_chunk = MAX_LINT_FAMILY_LOC // 5
        lf_parts = (
            ("lint_antifootgun.pion", MAX_LINT_FAMILY_LOC - lf_chunk * 4),
            ("mutex_fix.pion", lf_chunk),
            ("strong_temp.pion", lf_chunk),
            ("trait_call_fix.pion", lf_chunk),
            ("lint_purity.pion", lf_chunk),
            ("lint_synth_test.pion", 500),
        )
        for fn, count in lf_parts:
            with open(os.path.join(lf_dir, fn), "w") as f:
                f.write("\n" * count)
        warns = []
        errs = check_repo(tmp, warnings=warns)
        if (
            any("[lint-budget]" in e for e in errs)
            or not any(f"[lint-budget] total non-test lint family headroom < {LOW_HEADROOM_WARN} ({MAX_LINT_FAMILY_LOC} / {MAX_LINT_FAMILY_LOC}, headroom=0)" in w for w in warns)
        ):
            print(f"FAIL self-test: lint family at exact limit {MAX_LINT_FAMILY_LOC}: errs={errs} warns={warns}", file=sys.stderr)
            return 1
        with open(os.path.join(lf_dir, "lint_purity.pion"), "a") as f:
            f.write("\n")
        errs = check_repo(tmp)
        if not any(f"[lint-budget] total non-test core/{{lint*,strong_temp,mutex_fix,trait_call_fix}}.pion LOC is {MAX_LINT_FAMILY_LOC + 1} (limit <= {MAX_LINT_FAMILY_LOC})" in e for e in errs):
            print(f"FAIL self-test: failed to catch lint family overflow: {errs}", file=sys.stderr)
            return 1
        for fn, _ in lf_parts:
            os.remove(os.path.join(lf_dir, fn))

    seam_errs = index_writes_self_test() + ss_names_self_test() + cli_seams_self_test() + cas_class_self_test() + body_reads_self_test() + tmp_names_self_test() + slice_emit_self_test() + pionc_build_self_test() + size_rows_self_test() + trap_exec_self_test() + sh_func_env_leak_self_test() + rc_stubs_self_test() + rc_stubs_x64_self_test() + ungated_new_files_self_test() + pion_builtin_lits_self_test()
    if seam_errs:
        for e in seam_errs:
            print("FAIL self-test: " + e, file=sys.stderr)
        return 1
    print("[PASS] check-invariants.sh --self-test (clean + 4 indexed tables + ss names: 3 violations + 19 hotspot LOC boundaries + 1 tls_macos.c LOC boundary + 1 lint family LOC boundary + ungated new files: 4 e2e/unit violations, 4 stale warnings + pion builtin lits: 3 violations, 1 boundary pass + orphan e2e: 2 violations, 3 accepted forms + 4 pionc size boundaries + 13 violation gates + borrow cert bridge: 13 violations, 2 accepted forms + cli seams: 14 violations, 7 accepted forms + cas class: 12 violations + body reads: 14 violations + tmp names: 5 violations + slice emit: 4 violations + pionc build: 4 violations + size rows: 7 violations + trap exec: 5 violations + sh func env leak: 22 violations + rc stubs: 7 violations + rc stubs x64: 12 violations)")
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
    warnings: list[str] = []
    notes: list[str] = []
    errs = check_repo(repo_root, out_dir, warnings=warnings, notes=notes)
    for n in notes:
        print(n)
    for w in warnings:
        print(f"[WARN] {w}", file=sys.stderr)
    if errs:
        for e in errs:
            print(f"INVARIANT VIOLATION: {e}", file=sys.stderr)
        return 1
    print(f"[PASS] check-invariants.sh ({repo_root})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
PYEOF
