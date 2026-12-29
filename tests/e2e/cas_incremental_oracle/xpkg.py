#!/usr/bin/env python3
"""Warm-vs-cold differential fuzzer for cross-package incremental caching.

Generates randomized two-package workspaces (`dep` + `client`) with mutable
dependency declarations (private/public functions, constants, externs, generic
functions, structs, enums with reordering, traits, inherent methods, default
parameters) and client-side alias collisions (local structs/enums/traits and
type names colliding with import aliases, re-exports, and optional extra files
past package grouping thresholds).

At each step, edits `dep/src/lib.pion` and compares a persistent warm CAS
(`PION_CACHE_DIR=cw-<cmd>`) against a freshly created unique cold CAS directory
for every command in `--cmds` (`check`, `check-tests`, `build`, `test`, `lint`).
Any difference is confirmed by re-running the cold command once to separate
deterministic mismatches from `cold_unstable`.

Exit status 0 when all comparisons match with zero anomalies (and, when
`--deadline 0`, all expected comparisons completed); 1 on any mismatch,
anomaly, incomplete non-deadline run, or zero completed comparisons.
"""

import argparse
import collections
import concurrent.futures
import json
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time

VALID_CMDS = ("check", "check-tests", "build", "test", "lint")
VARIANT_NAMES = ("Foo", "Bar", "Baz")
FN_NAMES = ("get_a", "get_b", "Foo", "Bar")
TYPE_NAMES = ("Thing", "Local0", "Other")
FIXED_USE_VALUES = {
    "alt": 7,
    "fv": 7,
    "alenum": 8,
    "altrait": 7,
    "evar": 7,
    "epat": 7,
    "lit": 4,
    "reex": 1,
}
STRIP_ENV_PREFIXES = ("PION_REMOTE_CAS_",)
STRIP_ENV_KEYS = (
    "PION_TRACE_CAS",
    "PION_CAS_TRACE",
    "PION_TRACE_WASM_TIME",
    "PION_CHECK_SERVER_TRACE",
    "PION_SIG_TRACE_DEMAND",
    "PION_REACH_TRACE_EXPORTS",
    "PION_DIAG_TEST",
    "PION_DIAG_COMPILE",
    "PION_TEST_REPORT",
    "PION_SCALE_METRICS_OUT",
    "PION_PROF_OUT",
    "PION_PROF_CPU_OUT",
    "PION_PREBUILT_REPORT",
    "PION_DEP_CACHE_DIR",
    "PION_GIT_CACHE_DIR",
    "PION_REGISTRY_CACHE_DIR",
    "PION_CACHE_SALT",
    "PION_KEEP_NATIVE_SSA",
)
CMD_TIMEOUT = 120
RUN_TIMEOUT = 20

POSITIVE_CLIENT_FILES = {
    "a.pion": (
        'import "dep" as D\n'
        "pub fn from_a() -> Int { D::mk().b + D::K }\n"
    ),
    "main.pion": (
        'import "dep" as D\n'
        "pub fn total_val() -> Int {\n"
        "  from_a() + D::get_a() + D::value() + D::mode_code(D::Alpha)\n"
        "}\n"
        "pub fn main(w : World) -> Int {\n"
        "  io_println(w, total_val().to_string())\n"
        "  0\n"
        "}\n"
    ),
    "pos_test.pion": (
        'import "dep" as D\n'
        'test "pos_exact" {\n'
        '  debug_assert(D::get_a() == 6, "get_a")\n'
        '  debug_assert(D::mode_code(D::Alpha) == 10, "alpha")\n'
        '  debug_assert(total_val() == 27, "total")\n'
        "}\n"
    ),
}


def _positive_dep(variants, priv_body, get_a_body, extra=""):
    return (
        "pub struct Base { pub b : Int }\n"
        "pub fn mk() -> Base { Base::{ b: 1 } }\n"
        "pub enum Mode { %s }\n"
        "pub fn mode_code(m : Mode) -> Int { match m { Alpha => 10; Beta => 20 } }\n"
        "fn priv_h() -> Int { %s }\n"
        "pub fn get_a() -> Int { %s }\n"
        "pub let K : Int = 7\n"
        "pub fn value(x~ : Int = 1 + 2) -> Int { x }\n"
        "%s" % (variants, priv_body, get_a_body, extra)
    )


POSITIVE_STEPS = (
    ("pos-init", _positive_dep("Alpha; Beta", "2", "4 + priv_h()")),
    (
        "pos-priv-edit",
        _positive_dep(
            "Alpha; Beta",
            "1 + 1",
            "4 + priv_h()",
            "fn hidden() -> Int { 99 }\n",
        ),
    ),
    (
        "pos-vswap",
        _positive_dep(
            "Beta; Alpha",
            "1 + 1",
            "4 + priv_h()",
            "fn hidden() -> Int { 99 }\npub fn extra() -> Int { 5 }\n",
        ),
    ),
    (
        "pos-value-change",
        _positive_dep(
            "Beta; Alpha",
            "1 + 1",
            "6 + priv_h()",
            "fn hidden() -> Int { 99 }\npub fn extra() -> Int { 5 }\n",
        ),
    ),
    (
        "pos-restore-pass",
        _positive_dep(
            "Beta; Alpha",
            "1 + 1",
            "(2 + 2) + priv_h()",
            "fn hidden() -> Int { 99 }\npub fn extra() -> Int { 5 }\n",
        ),
    ),
)
POSITIVE_EXPECTATIONS = {
    "pos-init": ("27\n", True),
    "pos-priv-edit": ("27\n", True),
    "pos-vswap": ("27\n", True),
    "pos-value-change": ("29\n", False),
    "pos-restore-pass": ("27\n", True),
}


def make_item(rng, kind=None):
    k = kind or rng.choice(
        ("fn", "fn", "let", "let", "enum", "enum", "struct", "trait", "inh", "ext", "gfn")
    )
    vis = rng.random() < 0.4
    if k in ("fn", "let", "ext", "gfn"):
        return [k, vis, rng.choice(FN_NAMES), rng.randrange(9)]
    if k == "enum":
        return [k, vis, "E%d" % rng.randrange(4), tuple(rng.sample(VARIANT_NAMES, rng.randrange(1, 3)))]
    if k == "struct":
        return [k, vis, rng.choice(TYPE_NAMES), 0]
    if k == "trait":
        return [k, vis, "Tr%d" % rng.randrange(2), rng.choice(("score", "m_x"))]
    return ["inh", vis, "Thing", rng.choice(("score", "m_x"))]


def render_item(it):
    k, vis, name, extra = it
    pub = "pub " if vis else ""
    if k == "fn":
        return "%sfn %s() -> Int { %d }" % (pub, name, extra)
    if k == "gfn":
        return "%sfn %s[T](x : T) -> T { x }" % (pub, name)
    if k == "ext":
        return '%sextern "C" fn %s() -> Int' % (pub, name)
    if k == "let":
        return "%slet %s : Int = %d" % (pub, name, extra)
    if k == "enum":
        return "%senum %s { %s }" % (pub, name, "; ".join(extra))
    if k == "struct":
        return "%sstruct %s { n : Int }" % (pub, name)
    if k == "trait":
        return (
            "%strait %s { fn %s(self : Self) -> Int }\n"
            "impl %s for Base { fn %s(self : Base) -> Int { 3 } }"
            % (pub, name, extra, name, extra)
        )
    return "%sfn Base::%s(self : Base) -> Int { 9 }" % (pub, extra)


def render_dep(state):
    src = (
        "pub struct Base { pub b : Int }\n"
        "pub fn mk() -> Base { Base::{ b: 1 } }\n"
        + "".join("pub fn pad%d() -> Int { %d }\n" % (i, i) for i in range(1, 5))
    )
    if state["gen"]:
        src += "pub fn id[T](x : T) -> T { x }\n"
    if state["dflt"]:
        src += "pub fn value(x~ : Int = 1 + 2) -> Int { x }\n"
    return src + "".join(render_item(it) + "\n" for it in state["items"])


def gen_client(rng, items):
    files = {"a.pion": "", "main.pion": "", "c_test.pion": ""}
    calls = []
    tcalls = []
    fixed_asserts = []
    fixed_sum = 0
    all_fixed = True
    count = rng.randrange(1, 5)
    for i in range(count):
        al = "Al%d" % i if rng.random() < 0.7 else rng.choice(("D%d" % i, "Local0", "Int"))
        use = rng.choice((
            "alt", "alt", "alenum", "alenum", "altrait",
            "fv", "val", "call", "evar", "epat", "cpat", "meth", "lit", "reex",
        ))
        is_test = rng.random() < 0.2
        target = "c_test.pion" if is_test else "main.pion"
        split = rng.random() < 0.4
        imp_file = "a.pion" if (split and not is_test) else target
        nm = rng.choice(FN_NAMES)
        vn = rng.choice(VARIANT_NAMES)
        imp = 'import "dep" as %s\n' % al
        if imp in files[imp_file]:
            imp = ""
        body = ""
        if use == "alt":
            body = (
                "pub struct %s { n : Int }\n"
                "pub fn %s::%s() -> Int { 7 }\n"
                "pub fn u%d() -> Int { %s::%s() }\n"
                % (al, al, nm, i, al, nm)
            )
        elif use == "fv":
            body = (
                "pub struct %s { n : Int }\n"
                "pub fn %s::%s() -> Int { 7 }\n"
                "pub fn u%d() -> Int { let f : () -> Int = %s::%s; f() }\n"
                % (al, al, nm, i, al, nm)
            )
        elif use == "alenum":
            body = (
                "pub enum %s { %s; Zed }\n"
                "pub fn p%d(v : %s) -> Int { match v { %s::%s => 7; _ => 1 } }\n"
                "pub fn u%d() -> Int { p%d(%s::%s) + p%d(%s::Zed) }\n"
                % (al, vn, i, al, al, vn, i, i, al, vn, i, al)
            )
        elif use == "altrait":
            body = (
                "pub trait %s { fn m_x(self : Self) -> Int }\n"
                "impl %s for Int { fn m_x(self : Int) -> Int { self + 6 } }\n"
                "pub fn u%d() -> Int { %s::m_x(1) }\n"
                % (al, al, i, al)
            )
        elif use == "val":
            body = "pub fn u%d() -> Int { %s::%s + 1 }\n" % (i, al, nm)
        elif use == "call":
            body = "pub fn u%d() -> Int { %s::%s() + 1 }\n" % (i, al, nm)
        elif use == "evar":
            enums = [x for x in items if x[0] == "enum"]
            chosen = rng.choice(enums) if enums else None
            en = chosen[2] if chosen else "E0"
            vv = rng.choice(chosen[3]) if chosen else vn
            if rng.random() < 0.6:
                body = (
                    "pub fn u%d() -> Int { let x : %s::%s = %s::%s; "
                    "match x { %s::%s => 7; _ => 2 } }\n"
                    % (i, al, en, al, vv, al, vv)
                )
            else:
                body = (
                    "pub fn u%d() -> Int { let x : %s::%s = %s::%s; "
                    "match x { %s::%s => 7 } }\n"
                    % (i, al, en, al, vv, al, vv)
                )
        elif use == "epat":
            body = (
                "pub fn u%d() -> Int { match %s::%s { %s::%s => 7; _ => 0 } }\n"
                % (i, al, vn, al, vn)
            )
        elif use == "cpat":
            body = (
                "pub fn u%d() -> Int { match 7 { %s::%s => 7; _ => 0 } }\n"
                % (i, al, rng.choice(FN_NAMES))
            )
        elif use == "meth":
            body = "pub fn u%d() -> Int { %s::mk().%s() }\n" % (
                i, al, rng.choice(("score", "m_x"))
            )
        elif use == "lit":
            body = (
                "pub fn u%d() -> Int { let t = %s::%s::{ n: 4 }; t.n }\n"
                % (i, al, rng.choice(TYPE_NAMES))
            )
        elif use == "reex":
            body = (
                "pub use %s::Base as Rb%d\n"
                "pub fn u%d() -> Int { let b : Rb%d = %s::mk(); b.b }\n"
                % (al, i, i, i, al)
            )
        files[imp_file] = imp + files[imp_file]
        if imp_file == "a.pion":
            files[imp_file] += "pub fn ok%d() -> Int { %s::pad1() }\n" % (i, al)
        files[target] += body
        call_expr = "u%d()" % i
        (tcalls if is_test else calls).append(call_expr)
        if use in FIXED_USE_VALUES:
            fv = FIXED_USE_VALUES[use]
            fixed_asserts.append((call_expr, fv))
            fixed_sum += fv
        else:
            all_fixed = False
    if rng.random() < 0.25:
        files["a.pion"] += "".join("pub fn z%d() -> Int { %d }\n" % (j, j) for j in range(3))
    big = rng.random() < 0.15
    files["main.pion"] += (
        "pub fn main(w : World) -> Int { io_println(w, (%s).to_string()); 0 }\n"
        % (" + ".join(calls) or "0")
    )
    asserts = [
        'debug_assert(%s == %d, "%s")' % (expr, val, expr)
        for expr, val in fixed_asserts
    ]
    all_calls = tcalls + calls
    if all_calls and all_fixed:
        asserts.append(
            'debug_assert(%s == %d, "sum")' % (" + ".join(all_calls), fixed_sum)
        )
    elif all_calls:
        asserts.append('debug_assert(%s >= 0, "ok")' % (" + ".join(all_calls)))
    else:
        asserts.append('debug_assert(0 == 0, "empty")')
    files["c_test.pion"] += 'test "c" {\n  %s\n}\n' % "\n  ".join(asserts)
    if big:
        for j in range(16):
            files["f%02d.pion" % j] = "pub fn f%02d() -> Int { %d }\n" % (j, j)
    out = {}
    for name, content in files.items():
        if not content:
            continue
        lines = content.split("\n")
        imps = [ln for ln in lines if ln.startswith("import ")]
        rest = [ln for ln in lines if not ln.startswith("import ")]
        uniq_imps = list(dict.fromkeys(imps))
        out[name] = "\n".join(uniq_imps) + ("\n" if uniq_imps else "") + "\n".join(rest)
    return out


def mutate_dep(rng, state):
    nxt = {
        "gen": state["gen"],
        "dflt": state["dflt"],
        "items": [list(x) for x in state["items"]],
    }
    items = nxt["items"]
    op = rng.random()
    if op < 0.34 or not items:
        items.insert(rng.randrange(len(items) + 1), make_item(rng))
        what = "add"
    elif op < 0.52:
        items.pop(rng.randrange(len(items)))
        what = "del"
    elif op < 0.67 and len(items) > 1:
        i, j = rng.sample(range(len(items)), 2)
        items[i], items[j] = items[j], items[i]
        what = "swap"
    elif op < 0.72 and any(x[0] == "enum" and len(x[3]) >= 2 for x in items):
        enum_item = rng.choice([x for x in items if x[0] == "enum" and len(x[3]) >= 2])
        variants = list(enum_item[3])
        i, j = rng.sample(range(len(variants)), 2)
        variants[i], variants[j] = variants[j], variants[i]
        enum_item[3] = tuple(variants)
        what = "vswap"
    elif op < 0.85:
        x = rng.choice(items)
        x[1] = not x[1]
        what = "vis"
    elif op < 0.93:
        x = rng.choice(items)
        y = make_item(rng, x[0])
        x[2], x[3] = y[2], y[3]
        what = "ren"
    elif op < 0.97:
        nxt["gen"] = not nxt["gen"]
        what = "gen"
    else:
        nxt["dflt"] = not nxt["dflt"]
        what = "dflt"
    return nxt, what


def dep_item_key(it):
    if it[0] in ("fn", "let", "ext", "gfn"):
        return (True, it[2])
    return (it[0], it[2], it[3] if it[0] == "inh" else 0)


def write_if_changed(ws, rel, content):
    path = os.path.join(ws, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    if os.path.isfile(path):
        with open(path, encoding="utf-8") as f:
            if f.read() == content:
                return
    with open(path, "w", encoding="utf-8") as f:
        f.write(content)


def env_for(home, cache, tmpdir):
    env = dict(os.environ)
    for key in list(env):
        if key in STRIP_ENV_KEYS or key.startswith(STRIP_ENV_PREFIXES):
            env.pop(key, None)
    env["HOME"] = home
    env["XDG_CACHE_HOME"] = os.path.join(home, ".cache")
    env["PION_CACHE_DIR"] = cache
    env["TMPDIR"] = tmpdir
    env["TEMP"] = tmpdir
    env["TMP"] = tmpdir
    return env


def make_replacements(ws, home, cache, tmpdir, out_dir=None):
    pairs = []
    seen = set()
    for raw, tag in (
        (out_dir, "<OUT>"),
        (tmpdir, "<TMP>"),
        (cache, "<CAS>"),
        (home, "<HOME>"),
        (ws, "<WS>"),
    ):
        if not raw:
            continue
        for p in (os.path.realpath(raw), os.path.abspath(raw), raw):
            p = p.rstrip(os.sep)
            if p and p not in seen:
                seen.add(p)
                pairs.append((p, tag))
    pairs.sort(key=lambda kv: len(kv[0]), reverse=True)
    return [
        (re.compile(re.escape(p) + r"(?=$|[/\\:\s'\",)\]}])"), tag)
        for p, tag in pairs
    ]


def normalize_str(text, replacements):
    out = text
    for pat, tag in replacements:
        out = pat.sub(tag, out)
    return out


def normalize_obj(obj, replacements):
    if isinstance(obj, str):
        return normalize_str(obj, replacements)
    if isinstance(obj, list):
        return [normalize_obj(x, replacements) for x in obj]
    if isinstance(obj, dict):
        return {k: normalize_obj(v, replacements) for k, v in obj.items()}
    return obj


def _reject_json_const(token):
    raise ValueError("invalid JSON constant: %s" % token)


def _is_nonneg_int(val):
    return isinstance(val, int) and not isinstance(val, bool) and val >= 0


def parse_test_json(stdout_raw, rc, norm_stderr, replacements):
    text = stdout_raw.strip()
    if not text:
        return None, "TEST_EMPTY_STDOUT", False
    try:
        doc = json.loads(text, parse_constant=_reject_json_const)
    except ValueError as e:
        return None, "TEST_INVALID_JSON:%s" % e, False
    if not isinstance(doc, dict):
        return None, "TEST_JSON_NOT_OBJECT", False
    if "protocol_error" in doc:
        return None, "TEST_PROTOCOL_ERROR:%s" % doc["protocol_error"], False
    ok = doc.get("ok")
    if not isinstance(ok, bool):
        return None, "TEST_BAD_OK_FIELD", False
    if (rc == 0) != ok:
        return None, "TEST_RC_OK_MISMATCH(rc=%d,ok=%s)" % (rc, ok), False
    if "diagnostics" in doc:
        diags = doc["diagnostics"]
        if not isinstance(diags, list) or not all(isinstance(d, dict) for d in diags):
            return None, "TEST_BAD_DIAGNOSTICS_FIELD", False
    if "error" in doc:
        if not isinstance(doc["error"], str) or not doc["error"].strip():
            return None, "TEST_BAD_ERROR_FIELD", False

    report_keys = ("tests", "passed", "failed", "total")
    has_report_key = any(k in doc for k in report_keys)
    is_report = False
    passed = 0
    failed = 0
    if has_report_key:
        missing = [k for k in report_keys if k not in doc]
        if missing:
            return None, "TEST_MISSING_REPORT_FIELDS:%s" % ",".join(missing), False
        if "diagnostics" in doc or "error" in doc:
            return None, "TEST_MIXED_REPORT_AND_ERROR", False
        passed = doc["passed"]
        failed = doc["failed"]
        total = doc["total"]
        if not (_is_nonneg_int(passed) and _is_nonneg_int(failed) and _is_nonneg_int(total)):
            return None, "TEST_BAD_COUNTS_FIELD", False
        tests = doc["tests"]
        if not isinstance(tests, list):
            return None, "TEST_BAD_TESTS_FIELD", False
        actual_passed = 0
        actual_failed = 0
        for t in tests:
            if (
                not isinstance(t, dict)
                or not isinstance(t.get("pkg"), str)
                or not t["pkg"]
                or not isinstance(t.get("name"), str)
                or not t["name"]
                or not isinstance(t.get("ok"), bool)
                or ("output" in t and not isinstance(t["output"], str))
            ):
                return None, "TEST_BAD_TEST_ENTRY", False
            if t["ok"]:
                actual_passed += 1
            else:
                actual_failed += 1
        if (
            total != len(tests)
            or passed + failed != total
            or actual_passed != passed
            or actual_failed != failed
            or ok != (failed == 0)
        ):
            return (
                None,
                "TEST_REPORT_COUNT_MISMATCH(ok=%s,total=%d,passed=%d,failed=%d,len=%d,ok_sum=%d,fail_sum=%d)"
                % (ok, total, passed, failed, len(tests), actual_passed, actual_failed),
                False,
            )
        if "deps_skipped" in doc and not _is_nonneg_int(doc["deps_skipped"]):
            return None, "TEST_BAD_DEPS_SKIPPED_FIELD", False
        if "packages" in doc:
            pkgs = doc["packages"]
            if not isinstance(pkgs, list) or not all(isinstance(p, str) for p in pkgs):
                return None, "TEST_BAD_PACKAGES_FIELD", False
        is_report = True
    elif ok is False and ("diagnostics" in doc or "error" in doc):
        if "diagnostics" in doc and not doc["diagnostics"] and "error" not in doc:
            return None, "TEST_EMPTY_DIAGNOSTICS_ERROR", False
    else:
        return None, "TEST_UNEXPECTED_JSON_SHAPE", False

    norm_doc = normalize_obj(doc, replacements)
    doc_json = json.dumps(norm_doc, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
    test_passed = (
        is_report
        and rc == 0
        and ok is True
        and passed > 0
        and failed == 0
        and norm_stderr == ""
    )
    return doc_json, None, test_passed


def check_positive_expectation(step, cmd, res):
    what, _ = POSITIVE_STEPS[step % len(POSITIVE_STEPS)]
    exp_stdout, exp_test_ok = POSITIVE_EXPECTATIONS[what]
    if cmd in ("check", "check-tests", "lint"):
        if res["rc"] != 0:
            return "POS_EXPECT_RC(%s expected=0 got=%s)" % (cmd, res["rc"])
        text = res["stdout"].strip()
        if not text:
            return "POS_EXPECT_EMPTY_JSON(%s)" % cmd
        try:
            doc = json.loads(text, parse_constant=_reject_json_const)
        except ValueError as e:
            return "POS_EXPECT_INVALID_JSON(%s:%s)" % (cmd, e)
        if not isinstance(doc, dict):
            return "POS_EXPECT_JSON_NOT_OBJECT(%s)" % cmd
        if doc.get("ok") is not True:
            return "POS_EXPECT_OK_FALSE(%s)" % cmd
        diags = doc.get("diagnostics")
        if not isinstance(diags, list) or len(diags) != 0:
            return "POS_EXPECT_DIAGNOSTICS(%s count=%r)" % (
                cmd, len(diags) if isinstance(diags, list) else type(diags).__name__
            )
        return None
    if cmd == "build":
        if res["rc"] != 0:
            return "POS_EXPECT_BUILD_RC(expected=0 got=%s)" % res["rc"]
        if res["run_rc"] != 0:
            return "POS_EXPECT_BUILD_RUN_RC(expected=0 got=%s)" % res["run_rc"]
        if res["run_stdout"] != exp_stdout:
            return "POS_EXPECT_BUILD_STDOUT(expected=%r got=%r)" % (exp_stdout, res["run_stdout"])
        if res["run_stderr"] != "":
            return "POS_EXPECT_BUILD_STDERR(expected='' got=%r)" % res["run_stderr"]
        return None
    if cmd == "test":
        exp_rc = 0 if exp_test_ok else 1
        exp_passed = 1 if exp_test_ok else 0
        exp_failed = 0 if exp_test_ok else 1
        if res["rc"] != exp_rc:
            return "POS_EXPECT_TEST_RC(expected=%d got=%s)" % (exp_rc, res["rc"])
        doc_json = res.get("doc_json")
        if not doc_json:
            return "POS_EXPECT_TEST_REPORT_MISSING"
        doc = json.loads(doc_json)
        if (
            not isinstance(doc, dict)
            or not isinstance(doc.get("tests"), list)
            or "error" in doc
            or "diagnostics" in doc
        ):
            return "POS_EXPECT_TEST_REPORT_REQUIRED"
        if (
            doc.get("ok") is not exp_test_ok
            or doc.get("total") != 1
            or doc.get("passed") != exp_passed
            or doc.get("failed") != exp_failed
        ):
            return (
                "POS_EXPECT_TEST_COUNTS(expected ok=%s,total=1,passed=%d,failed=%d got ok=%r,total=%r,passed=%r,failed=%r)"
                % (
                    exp_test_ok, exp_passed, exp_failed,
                    doc.get("ok"), doc.get("total"), doc.get("passed"), doc.get("failed"),
                )
            )
        hits = [
            t for t in doc["tests"]
            if t.get("pkg") == "client" and t.get("name") == "pos_exact"
        ]
        if len(hits) != 1 or hits[0].get("ok") is not exp_test_ok:
            return "POS_EXPECT_TEST_ENTRY(client::pos_exact expected ok=%s got=%r)" % (
                exp_test_ok, doc["tests"]
            )
        return None
    raise ValueError("unknown command: %s" % cmd)


def make_result(
    cmd,
    rc,
    stdout,
    stderr,
    anomaly=None,
    run_rc=None,
    run_stdout="",
    run_stderr="",
    doc_json=None,
    test_passed=False,
):
    res = {
        "cmd": cmd,
        "rc": rc,
        "stdout": stdout,
        "stderr": stderr,
        "anomaly": anomaly,
    }
    if cmd == "build":
        res["run_rc"] = run_rc
        res["run_stdout"] = run_stdout
        res["run_stderr"] = run_stderr
    elif cmd == "test":
        if doc_json is not None:
            res["doc_json"] = doc_json
        res["test_passed"] = test_passed
    return res


def result_key(res):
    cmd = res["cmd"]
    if cmd == "build":
        return (
            cmd,
            res["rc"],
            res["stdout"],
            res["stderr"],
            res["run_rc"],
            res["run_stdout"],
            res["run_stderr"],
            res["anomaly"],
        )
    if cmd == "test":
        return (
            cmd,
            res["rc"],
            res.get("doc_json", res["stdout"]),
            res["stderr"],
            res["anomaly"],
        )
    return (cmd, res["rc"], res["stdout"], res["stderr"], res["anomaly"])


def run_cmd(pionc, home, ws, cache, cmd):
    tmpdir = os.path.join(ws, "tmp")
    os.makedirs(tmpdir, exist_ok=True)
    env = env_for(home, cache, tmpdir)
    out_dir = None
    out_bin = None
    if cmd == "build":
        out_dir = tempfile.mkdtemp(dir=tmpdir, prefix="out_")
        out_bin = os.path.join(out_dir, "app")
    try:
        if cmd == "check":
            argv = [pionc, "check", "--json", "--workspace", ws]
        elif cmd == "check-tests":
            argv = [pionc, "check", "--json", "--include-tests", "--workspace", ws]
        elif cmd == "lint":
            argv = [pionc, "lint", "--json", "--workspace", ws]
        elif cmd == "build":
            argv = [pionc, "build", "-o", out_bin, os.path.join(ws, "client")]
        elif cmd == "test":
            argv = [pionc, "test", "--json", "--workspace", ws]
        else:
            raise ValueError("unknown command: %s" % cmd)

        repl = make_replacements(ws, home, cache, tmpdir, out_dir=out_dir)
        try:
            proc = subprocess.run(
                argv,
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=CMD_TIMEOUT,
            )
        except subprocess.TimeoutExpired:
            return make_result(cmd, None, "", "", anomaly="TIMEOUT %s" % cmd)

        norm_out = normalize_str(proc.stdout, repl)
        norm_err = normalize_str(proc.stderr, repl)
        if proc.returncode < 0:
            return make_result(
                cmd,
                proc.returncode,
                norm_out,
                norm_err,
                anomaly="SIGNAL %d %s" % (proc.returncode, cmd),
            )

        if cmd == "build":
            if proc.returncode != 0:
                return make_result(cmd, proc.returncode, norm_out, norm_err)
            if not (os.path.isfile(out_bin) and os.access(out_bin, os.X_OK)):
                return make_result(
                    cmd,
                    0,
                    norm_out,
                    norm_err,
                    anomaly="BUILD_MISSING_ARTIFACT",
                )
            try:
                run_proc = subprocess.run(
                    [out_bin],
                    cwd=ws,
                    env=env,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    timeout=RUN_TIMEOUT,
                )
            except subprocess.TimeoutExpired:
                return make_result(
                    cmd,
                    0,
                    norm_out,
                    norm_err,
                    anomaly="BUILD_RUN_TIMEOUT",
                )
            run_out = normalize_str(run_proc.stdout, repl)
            run_err = normalize_str(run_proc.stderr, repl)
            run_anomaly = (
                "BUILD_RUN_SIGNAL %d" % run_proc.returncode
                if run_proc.returncode < 0
                else None
            )
            return make_result(
                cmd,
                0,
                norm_out,
                norm_err,
                anomaly=run_anomaly,
                run_rc=run_proc.returncode,
                run_stdout=run_out,
                run_stderr=run_err,
            )

        if cmd == "test":
            doc_json, parse_err, test_passed = parse_test_json(
                proc.stdout, proc.returncode, norm_err, repl
            )
            return make_result(
                cmd,
                proc.returncode,
                norm_out,
                norm_err,
                anomaly=parse_err,
                doc_json=doc_json,
                test_passed=test_passed,
            )

        return make_result(cmd, proc.returncode, norm_out, norm_err)
    finally:
        if out_dir is not None:
            shutil.rmtree(out_dir)


def classify(warm, cold):
    if warm["anomaly"] or cold["anomaly"]:
        return "anomaly"
    if warm["rc"] == 0 and cold["rc"] != 0:
        return "FALSE_HIT_accepts"
    if warm["rc"] != 0 and cold["rc"] == 0:
        return "warm_rejects_cold_ok"
    return "diag_or_output_differs"


def _deadline_exceeded(args, t0):
    return args.deadline > 0 and (time.monotonic() - t0) > args.deadline


def _execute_chain(chain_id, dir_name, args, pionc, work, cmds, t0, client_files, step_fn):
    if _deadline_exceeded(args, t0):
        return 0, 0, 0, 0, [], []
    ws = os.path.join(work, dir_name)
    os.makedirs(ws, exist_ok=False)
    try:
        home = os.path.join(ws, "home")
        os.makedirs(home, exist_ok=False)
        os.makedirs(os.path.join(ws, "tmp"), exist_ok=False)
        write_if_changed(ws, "pion.toml", '[workspace]\nmembers = ["dep", "client"]\n')
        write_if_changed(ws, "dep/pion.toml", '[package]\nname = "dep"\nversion = "0.1.0"\n')
        write_if_changed(
            ws,
            "client/pion.toml",
            '[package]\nname = "client"\nversion = "0.1.0"\n[dependencies]\ndep = { path = "../dep" }\n',
        )
        for rel, content in client_files.items():
            write_if_changed(ws, "client/src/" + rel, content)
        mismatches = []
        anomalies = []
        history = []
        cold_ok = 0
        cold_test_ok = 0
        cold_build_ok = 0
        compares = 0
        for step in range(args.steps):
            if _deadline_exceeded(args, t0):
                break
            what, dep_text = step_fn(step)
            write_if_changed(ws, "dep/src/lib.pion", dep_text)
            history.append((what, dep_text))
            for cmd in cmds:
                warm_dir = os.path.join(ws, "cw-" + cmd)
                warm = run_cmd(pionc, home, ws, warm_dir, cmd)
                cold_dir = tempfile.mkdtemp(dir=ws, prefix="cc_")
                try:
                    cold = run_cmd(pionc, home, ws, cold_dir, cmd)
                finally:
                    shutil.rmtree(cold_dir)
                compares += 1
                pos_err = None
                if chain_id == "pos" and cold["anomaly"] is None:
                    pos_err = check_positive_expectation(step, cmd, cold)
                    if pos_err is not None:
                        anomalies.append({
                            "side": "cold",
                            "chain": chain_id,
                            "step": step,
                            "cmd": cmd,
                            "edit": what,
                            "anomaly": pos_err,
                            "result": cold,
                        })
                if cold["anomaly"] is None and pos_err is None and cold["rc"] == 0:
                    cold_ok += 1
                    if cmd == "build":
                        cold_build_ok += 1
                    elif cmd == "test" and cold.get("test_passed"):
                        cold_test_ok += 1
                if warm["anomaly"]:
                    anomalies.append({
                        "side": "warm",
                        "chain": chain_id,
                        "step": step,
                        "cmd": cmd,
                        "edit": what,
                        "anomaly": warm["anomaly"],
                        "result": warm,
                    })
                if cold["anomaly"]:
                    anomalies.append({
                        "side": "cold",
                        "chain": chain_id,
                        "step": step,
                        "cmd": cmd,
                        "edit": what,
                        "anomaly": cold["anomaly"],
                        "result": cold,
                    })
                warm_k = result_key(warm)
                cold_k = result_key(cold)
                if warm_k != cold_k:
                    cold2_dir = tempfile.mkdtemp(dir=ws, prefix="cc2_")
                    try:
                        cold2 = run_cmd(pionc, home, ws, cold2_dir, cmd)
                    finally:
                        shutil.rmtree(cold2_dir)
                    if cold2["anomaly"]:
                        anomalies.append({
                            "side": "cold2",
                            "chain": chain_id,
                            "step": step,
                            "cmd": cmd,
                            "edit": what,
                            "anomaly": cold2["anomaly"],
                            "result": cold2,
                        })
                    kind = classify(warm, cold) if result_key(cold2) == cold_k else "cold_unstable"
                    mismatches.append((
                        kind, chain_id, step, cmd, what, warm, cold,
                        [h[1] for h in history[-3:]], client_files,
                    ))
        return compares, cold_ok, cold_test_ok, cold_build_ok, mismatches, anomalies
    finally:
        shutil.rmtree(ws)


def run_chain(idx, args, pionc, work, cmds, t0):
    rng = random.Random(args.seed * 1000003 + idx)
    state = {
        "gen": rng.random() < 0.6,
        "dflt": rng.random() < 0.3,
        "items": [make_item(rng) for _ in range(rng.randrange(0, 5))],
    }
    client_files = gen_client(rng, state["items"])

    def step_fn(step):
        nonlocal state
        what = "init"
        if step > 0:
            for _ in range(20):
                cand, what = mutate_dep(rng, state)
                keys = [dep_item_key(it) for it in cand["items"]]
                if len(set(keys)) == len(keys):
                    state = cand
                    break
        return what, render_dep(state)

    return _execute_chain(
        idx, "chain_%d" % idx, args, pionc, work, cmds, t0, client_files, step_fn
    )


def run_positive_chain(args, pionc, work, cmds, t0):
    def step_fn(step):
        return POSITIVE_STEPS[step % len(POSITIVE_STEPS)]

    return _execute_chain(
        "pos", "chain_pos", args, pionc, work, cmds, t0, POSITIVE_CLIENT_FILES, step_fn
    )


def parse_args(argv=None):
    ap = argparse.ArgumentParser(
        description="Cross-package warm-vs-cold differential fuzzer for cas_incremental_oracle."
    )
    ap.add_argument("--pionc", required=True, help="Path to pionc executable")
    ap.add_argument("--seed", type=int, default=1, help="RNG seed (default: 1)")
    ap.add_argument(
        "--xpkg-chains", "--chains",
        dest="xpkg_chains", type=int, default=200,
        help="Maximum number of random two-package chains (default: 200)",
    )
    ap.add_argument("--steps", type=int, default=8, help="Mutation steps per chain (default: 8)")
    ap.add_argument(
        "--workers", type=int, default=max(1, min(os.cpu_count() or 1, 6)),
        help="Parallel worker count (default: min(cpus, 6))",
    )
    ap.add_argument(
        "--cmds", default=",".join(VALID_CMDS),
        help="Comma-separated commands from %s (default: all)" % ",".join(VALID_CMDS),
    )
    ap.add_argument(
        "--deadline", type=float, default=60.0,
        help="Soft wall-clock deadline in seconds; 0 disables truncation (default: 60)",
    )
    ap.add_argument(
        "--positive-chain", action="store_true",
        help="Include the deterministic pass-edit-pass cross-package chain",
    )
    ap.add_argument(
        "--work", default="",
        help="Optional parent directory for this run's exclusive temp dir (auto-cleaned)",
    )
    ap.add_argument("--show", type=int, default=6, help="Max distinct failing chains to print")
    ap.add_argument("--json-out", default="", help="Optional path to write full mismatch JSON")
    return ap.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    pionc = os.path.abspath(args.pionc)
    cmds = [c.strip() for c in args.cmds.split(",") if c.strip()]
    if not cmds:
        print("FAIL (xpkg): --cmds must not be empty", file=sys.stderr)
        return 2
    bad_cmds = [c for c in cmds if c not in VALID_CMDS]
    if bad_cmds:
        print("FAIL (xpkg): unknown command(s): %s (valid: %s)" % (
            ", ".join(bad_cmds), ", ".join(VALID_CMDS)
        ), file=sys.stderr)
        return 2
    if args.xpkg_chains < 0 or args.steps < 1 or args.workers < 1 or args.deadline < 0:
        print("FAIL (xpkg): invalid numeric argument", file=sys.stderr)
        return 2
    if args.xpkg_chains == 0:
        print("[SUMMARY] cas_incremental_oracle xpkg: 0 chains requested (skipped)")
        return 0

    if args.work:
        parent = os.path.abspath(args.work)
        os.makedirs(parent, exist_ok=True)
        work = tempfile.mkdtemp(dir=parent, prefix="cas_xpkg.")
    else:
        work = tempfile.mkdtemp(prefix="cas_xpkg.")
    deadline_on = args.deadline > 0
    total_chains = args.xpkg_chains + (1 if args.positive_chain else 0)
    expected_total = total_chains * args.steps * len(cmds)
    t0 = time.monotonic()
    total = 0
    cold_ok = 0
    cold_test_ok = 0
    cold_build_ok = 0
    chains_run = 0
    all_mismatches = []
    all_anomalies = []
    try:
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as pool:
            futs = [
                pool.submit(run_chain, idx, args, pionc, work, cmds, t0)
                for idx in range(args.xpkg_chains)
            ]
            if args.positive_chain:
                futs.append(
                    pool.submit(run_positive_chain, args, pionc, work, cmds, t0)
                )
            for fut in futs:
                n, ok, t_ok, b_ok, res, anom = fut.result()
                total += n
                cold_ok += ok
                cold_test_ok += t_ok
                cold_build_ok += b_ok
                all_mismatches.extend(res)
                all_anomalies.extend(anom)
                if n > 0:
                    chains_run += 1
        truncated = total < expected_total
        counts = collections.Counter((r[0], r[3]) for r in all_mismatches)
        summary = {
            "seed": args.seed,
            "chains_run": chains_run,
            "positive_chain": args.positive_chain,
            "compares": total,
            "expected_compares": expected_total,
            "truncated": truncated,
            "cold_ok": cold_ok,
            "cold_test_ok": cold_test_ok,
            "cold_build_ok": cold_build_ok,
            "mismatch": len(all_mismatches),
            "anomalies": len(all_anomalies),
            "chains_with_mismatch": len({r[1] for r in all_mismatches}),
            "cmds": cmds,
            "by": {"%s/%s" % (k[0], k[1]): v for k, v in sorted(counts.items())},
            "secs": round(time.monotonic() - t0, 2),
        }
        print("[SUMMARY] cas_incremental_oracle xpkg: " + json.dumps(summary, ensure_ascii=False), flush=True)
        if args.json_out:
            out_dir = os.path.dirname(os.path.abspath(args.json_out))
            os.makedirs(out_dir, exist_ok=True)
            with open(args.json_out, "w", encoding="utf-8") as f:
                json.dump(
                    {
                        "summary": summary,
                        "mismatches": all_mismatches,
                        "anomalies": all_anomalies,
                    },
                    f,
                )
        for a in all_anomalies[: max(args.show, 1) * 2]:
            print(
                "--- ANOMALY (%s) chain %s step %d %s edit %s: %s"
                % (a["side"], a["chain"], a["step"], a["cmd"], a["edit"], a["anomaly"]),
                file=sys.stderr,
            )
        seen = set()
        for r in all_mismatches:
            if r[1] in seen:
                continue
            seen.add(r[1])
            if len(seen) > args.show:
                break
            print(
                "--- %s chain %s step %d %s edit %s\nWARM %s\nCOLD %s\nDEP %s\nCLIENT %s"
                % (
                    r[0], r[1], r[2], r[3], r[4],
                    str(r[5])[:260], str(r[6])[:420],
                    r[7][-1], json.dumps(r[8])[:900],
                ),
                file=sys.stderr,
            )
        if total == 0:
            print("FAIL (cas_incremental_oracle xpkg): 0 comparisons completed", file=sys.stderr)
            return 1
        if not deadline_on and total != expected_total:
            print(
                "FAIL (cas_incremental_oracle xpkg): incomplete run (%d != %d)"
                % (total, expected_total),
                file=sys.stderr,
            )
            return 1
        if all_anomalies or all_mismatches:
            print(
                "FAIL (cas_incremental_oracle xpkg, seed %d): %d mismatch(es) across %d chain(s), %d anomaly(ies) (%d compares)"
                % (
                    args.seed,
                    len(all_mismatches),
                    len({r[1] for r in all_mismatches}),
                    len(all_anomalies),
                    total,
                ),
                file=sys.stderr,
            )
            return 1
        return 0
    finally:
        shutil.rmtree(work)


if __name__ == "__main__":
    sys.exit(main())
