#!/usr/bin/env python3
"""Negative mutation gate of the trusted checkers (run through run_mutations.sh).

usage: mutations.py <pionc> <qbe> <work dir>

Every checker of the trusted base gets a known-good input it must accept (the
control) and independent single-edit mutants of that input it must reject,
each for the stated reason; a mutant that is accepted, or rejected for another
reason, fails the gate.

  qbe_tv          tests/soundness/tv/base.{before,after}.ssa, a correct
                  optimisation pair (`qbe-tv --pair --strict` validates it);
                  each mutant miscompiles the `after` side.
  qbe_contract    invalid QBE IL fed to `qbe -K` (the IL checks run before the
                  K1 backend contract); and the real arm64 / amd64_sysv frames
                  QBE emits for tests/qbe_contract/abi_frame.ssa with one save,
                  restore or stack adjustment broken, fed to check_abi.py's own
                  checker (check_both).
  borrow_cert     compiler/src/core/borrow_cert_core.pion, run natively: one
                  approved certificate, then the same certificate with one
                  violation each (use after a root write, a second mutable use,
                  a buffer move or element release under the borrow, an
                  unretained escape, a root that dies early, a step missing...).
  region_cert     production Region checker: one accepted source with five
                  single-edit violations of containment and ownership.
  lean            tests/soundness/lean, run when PION_SOUNDNESS_LEAN_PROJ is the
                  Lake project scripts/test-lean.sh builds ($LEAN_WORK/proj):
                  Lean checks tests/soundness/lean/Spec.lean about the code that
                  `pionc extract-lean` writes for the base kernels, and must
                  reject the named theorem about each mutant of them (a wrong
                  branch result, bound, constant, index or loop, a lost write, a
                  call that can panic). Without it these are listed as skipped.

PION_MUTATION_JOBS controls parallel extraction for the Lean batch (default 2).
PION_SOUNDNESS_LEAN_PATH, when set, runs `lean` directly with that LEAN_PATH
instead of invoking `lake env lean` (avoiding Lake invocations while another
`lake build` writes `.lake/`). Optional PION_SOUNDNESS_LD_LIBRARY_PATH and
PION_SOUNDNESS_DYLD_LIBRARY_PATH forward Lake's shared library search paths to
that `lean` process only.

Prints one row per case (PASS (rejected) / FAIL (accepted!) / FAIL (wrong
reason)) and a summary; exit 1 on any failure.
"""

import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys
import time

PIONC, QBE, WORK = (os.path.abspath(a) for a in sys.argv[1:4])
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
LEAN_PROJ = os.environ.get("PION_SOUNDNESS_LEAN_PROJ", "")
LEAN_PATH = os.environ.get("PION_SOUNDNESS_LEAN_PATH", "")
LEAN_LD_LIBRARY_PATH = os.environ.get("PION_SOUNDNESS_LD_LIBRARY_PATH", "")
LEAN_DYLD_LIBRARY_PATH = os.environ.get("PION_SOUNDNESS_DYLD_LIBRARY_PATH", "")

ROWS = []  # (chain, name, expected, status, detail)


def row(chain, name, expected, ok, detail, status=None):
    if status is None:
        status = "PASS (rejected)" if ok else detail[0]
        detail = detail if ok else detail[1]
    ROWS.append((chain, name, expected, status, detail))


def edit(text, old, new, nth=0):
    """Replace the nth occurrence of `old` (which must exist)."""
    pos = -1
    for _ in range(nth + 1):
        pos = text.find(old, pos + 1)
        if pos < 0:
            raise SystemExit("mutations.py: mutant anchor not found: %r (occurrence %d)" % (old, nth))
    return text[:pos] + new + text[pos + len(old):]


def run(argv, **kw):
    p = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300, **kw)
    return p.returncode, p.stdout.decode("utf-8", "replace")


def env_cas(name):
    e = dict(os.environ)
    e["PION_CACHE_DIR"] = os.path.join(WORK, "cas_" + name)
    e["PION_QBE"] = QBE
    return e


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


# ---------------------------------------------------------------- 1. qbe_tv

TV_MUTANTS = [
    # name, old, new, expected rejection
    ("arith_operator", "%a =w add %s, 1", "%a =w sub %s, 1", "phi argument differs"),
    ("dropped_store", "\tstorew %s, %p\n", "", "side effects differ"),
    ("compare_predicate", "csltw %x, %y", "csgtw %x, %y", "branch conditions differ"),
    ("phi_predecessor_value", "phi @lt %a, @ge %b", "phi @lt %a, @ge %a", "phi argument differs"),
    ("constant_fold_result", "add %x, 42", "add %x, 43", "side effects differ"),
    ("width_extension", "extsw %r", "extuw %r", "side effects differ"),
    ("swapped_branch_targets", "jnz %c, @lt, @ge", "jnz %c, @ge, @lt", "phi argument differs"),
    ("wrong_return_value", "ret %r", "ret %a", "return values differ"),
]

LOAD_TV_MUTANTS = [
    # name, old, new, expected rejection
    ("load_b10_missing_mask", "\t%t =w shr %v, 8\n\t%r =w and %t, 255", "\t%r =w shr %v, 8", "load forwarding not proved"),
    ("load_b10_wrong_shift", "%t =w shr %v, 8", "%t =w shr %v, 16", "load forwarding not proved"),
    ("load_b10_wrong_mask", "%r =w and %t, 255", "%r =w and %t, 65535", "load forwarding not proved"),
]


def chain_qbe_tv():
    tv = os.path.join(WORK, "qbe-tv")
    rc, out = run([PIONC, "build", "-o", tv, os.path.join(ROOT, "tools", "qbe_tv_cli")], env=env_cas("tv"))
    if rc != 0:
        row("qbe_tv", "build qbe-tv", "exit 0", False, ("FAIL (setup)", out[-400:]))
        return
    before = os.path.join(HERE, "tv", "base.before.ssa")
    after_text = open(os.path.join(HERE, "tv", "base.after.ssa")).read()
    rc, out = run([tv, "--pair", before, os.path.join(HERE, "tv", "base.after.ssa"), "--strict"])
    if rc != 0 or "VALIDATED f" not in out:
        row("qbe_tv", "control: correct pair", "validated", False, ("FAIL (control rejected)", out.strip()))
        return
    row("qbe_tv", "control: correct pair", "validated", True, "VALIDATED f", status="PASS (accepted)")
    for name, old, new, why in TV_MUTANTS:
        path = os.path.join(WORK, "tv_%s.after.ssa" % name)
        write(path, edit(after_text, old, new))
        rc, out = run([tv, "--pair", before, path])
        m = re.search(r"^REJECTED f: (.*)$", out, re.M)
        if rc == 1 and m and why in m.group(1):
            row("qbe_tv", name, why, True, m.group(1))
        elif rc == 0:
            row("qbe_tv", name, why, False, ("FAIL (accepted!)", out.strip()))
        else:
            row("qbe_tv", name, why, False, ("FAIL (wrong reason)", "rc=%d %s" % (rc, out.strip())))
    lbefore = os.path.join(ROOT, "tests", "tv", "load_good", "01_b10_load_shr_mask.before.ssa")
    lafter = os.path.join(ROOT, "tests", "tv", "load_good", "01_b10_load_shr_mask.after.ssa")
    lafter_text = open(lafter).read()
    rc, out = run([tv, "--pair", lbefore, lafter, "--load", "--strict"])
    if rc != 0 or "VALIDATED f" not in out:
        row("qbe_tv", "control: load forwarding (B10)", "validated", False, ("FAIL (control rejected)", out.strip()))
        return
    row("qbe_tv", "control: load forwarding (B10)", "validated", True, "VALIDATED f", status="PASS (accepted)")
    for name, old, new, why in LOAD_TV_MUTANTS:
        path = os.path.join(WORK, "tv_%s.after.ssa" % name)
        write(path, edit(lafter_text, old, new))
        rc, out = run([tv, "--pair", lbefore, path, "--load"])
        m = re.search(r"^REJECTED f: (.*)$", out, re.M)
        if rc == 1 and m and why in m.group(1):
            row("qbe_tv", name, why, True, m.group(1))
        elif rc == 0:
            row("qbe_tv", name, why, False, ("FAIL (accepted!)", out.strip()))
        else:
            row("qbe_tv", name, why, False, ("FAIL (wrong reason)", "rc=%d %s" % (rc, out.strip())))


# ---------------------------------------------------------------- 2. qbe -K / check_abi.py

K_CASES = [
    ("undefined_ssa_ref", "export function w $f(w %x) {\n@start\n\t%y =w add %x, %nope\n\tret %y\n}\n",
     "invalid type for second operand %nope"),
    ("class_mismatch", "export function w $f(w %x, l %p) {\n@start\n\t%y =w add %x, %p\n\t%z =l add %y, %y\n\tret %z\n}\n",
     "invalid type for first operand %y"),
    ("phi_wrong_predecessor", "export function w $f(w %x) {\n@start\n\tjnz %x, @a, @b\n@a\n\tjmp @j\n@b\n\tjmp @j\n"
     "@j\n\t%r =w phi @a 1, @start 2\n\tret %r\n}\n", "predecessors not matched in phi"),
    ("jump_to_undefined_block", "export function w $f(w %x) {\n@start\n\tjmp @missing\n}\n",
     "block @missing is used undefined"),
    ("store_to_w_address", "export function w $f(w %x) {\n@start\n\tstorew %x, %x\n\tret %x\n}\n",
     "invalid type for second operand %x in storew"),
    ("call_bad_argument", "export function w $f(w %x) {\n@start\n\t%r =w call $g(w %x, w)\n\tret %r\n}\n",
     "invalid argument"),
]

ABI_MUTANTS = [
    # name, target, old, new, occurrence, expected rejection
    ("arm64_callee_save_dropped", "arm64", "\tstr\tx19, [x29, 8392]\n", "", 0, "used but not saved"),
    ("arm64_restore_from_other_cell", "arm64", "\tldr\tx25, [x29, 8344]", "\tldr\tx25, [x29, 8336]", 0,
     "restored from"),
    ("arm64_epilogue_sp_unbalanced", "arm64", "\tmov\tx16, #8384", "\tmov\tx16, #8400", 1, "unbalanced"),
    ("amd64_callee_push_dropped", "amd64_sysv", "\tpushq %r12\n", "", 0, "used but not saved"),
    ("amd64_pops_out_of_order", "amd64_sysv", "\tpopq %r15\n\tpopq %r14\n", "\tpopq %r14\n\tpopq %r15\n", 0,
     "reversed"),
]


K_CONTROL = ("export function w $f(w %x, l %p) {\n@start\n\tjnz %x, @a, @b\n@a\n\t%y =w add %x, 1\n\tjmp @j\n"
             "@b\n\tstorew %x, %p\n\tjmp @j\n@j\n\t%r =w phi @a %y, @b 2\n\tret %r\n}\n")


def chain_qbe_contract():
    path = os.path.join(WORK, "k_control.ssa")
    write(path, K_CONTROL)
    rc, out = run([QBE, "-K", "-o", os.devnull, path])
    row("qbe -K", "control: valid IL", "exit 0", rc == 0, "exit 0" if rc == 0 else
        ("FAIL (control rejected)", out.strip()), status="PASS (accepted)" if rc == 0 else None)
    for name, ssa, why in K_CASES:
        path = os.path.join(WORK, "k_%s.ssa" % name)
        write(path, ssa)
        rc, out = run([QBE, "-K", "-o", os.devnull, path])
        if rc != 0 and why in out:
            row("qbe -K", name, why, True, re.sub(r"^qbe:.*?\.ssa:", "line ", out.strip().splitlines()[0]))
        elif rc == 0:
            row("qbe -K", name, why, False, ("FAIL (accepted!)", "exit 0"))
        else:
            row("qbe -K", name, why, False, ("FAIL (wrong reason)", out.strip()))
    sys.path.insert(0, os.path.join(ROOT, "tests", "qbe_contract"))
    import check_abi
    fixture = os.path.join(ROOT, "tests", "qbe_contract", "abi_frame.ssa")
    emitted = {}
    for t in sorted({m[1] for m in ABI_MUTANTS}):
        text, obj = check_abi.compile_both(QBE, fixture, t)
        try:
            check_abi.check_both(t, text, obj)
        except check_abi.Fail as e:
            row("check_abi", "control: %s frames" % t, "accepted", False, ("FAIL (control rejected)", str(e)))
            continue
        row("check_abi", "control: %s frames" % t, "accepted", True, "text + --obj", status="PASS (accepted)")
        emitted[t] = (text, obj)
    for name, t, old, new, nth, why in ABI_MUTANTS:
        if t not in emitted:
            continue
        text, obj = emitted[t]
        try:
            check_abi.check_both(t, edit(text, old, new, nth), obj)
        except check_abi.Fail as e:
            msg = str(e).splitlines()[0]
            if why in msg:
                row("check_abi", name, why, True, msg)
            else:
                row("check_abi", name, why, False, ("FAIL (wrong reason)", msg))
            continue
        row("check_abi", name, why, False, ("FAIL (accepted!)", "check_both passed"))


# ---------------------------------------------------------------- 3. borrow_cert_core

# The approved certificate: an interior slot pointer of array type 10, rooted in
# an outer owned binding 5, borrowed at statement 0 of 3, used up to statement 2;
# the steps at points 1 and 2 are pure. Each mutant changes one argument of
# base(...) (pion expressions) and must get the stated verdict.
BC_BASE = dict(stmts="3", tail="false", limit="3", bidx="0", start="1", end="3", last="2",
               kind="ArrSlotPtr(10)", root="OuterOwned(5)", wroots="[]", ms="2",
               s1="mk_step(1, Complete, false, false, false, NoEscape, [Pure])",
               s2="mk_step(2, Complete, false, false, false, NoEscape, [Pure])", extra="")
BC_MUTANTS = [
    ("use_after_root_write", dict(s2="mk_step(2, Complete, false, false, false, NoEscape, [RootWrite(5)])"),
     "InvalidatedByRootWrite"),
    ("second_mutable_use", dict(s1="mk_step(1, Complete, false, true, false, NoEscape, [Pure])"), "BorrowRebound"),
    ("rebind_while_borrowed", dict(s1="mk_step(1, Complete, true, false, false, NoEscape, [Pure])"), "BorrowRebound"),
    ("buffer_move_while_borrowed", dict(s1="mk_step(1, Complete, false, false, false, NoEscape, [SlotMove(10)])"),
     "InvalidatedBySlotMove"),
    ("element_release_while_borrowed", dict(s2="mk_step(2, Complete, false, false, false, NoEscape, [ObjRelease(0)])"),
     "InvalidatedByObjRelease"),
    ("unretained_escape", dict(s2="mk_step(2, Complete, false, false, false, Unretained, [Pure])"),
     "UnretainedEscape"),
    ("root_dies_early", dict(root="LocalOwned(5, 2)"), "RootNotLive"),
    ("root_dropped_mid_borrow", dict(s1="mk_step(1, Complete, false, false, true, NoEscape, [Pure])"), "RootNotLive"),
    ("missing_root", dict(root="Missing"), "MissingRoot"),
    ("step_missing", dict(s2=None), "CoverageGap"),
    ("incomplete_step", dict(s2="mk_step(2, Incomplete, false, false, false, NoEscape, [Pure])"), "CoverageGap"),
    ("last_use_after_interval", dict(stmts="4", limit="4", last="3"), "LastUseUncovered"),
    ("bad_interval_start", dict(start="2", s1="mk_step(2, Complete, false, false, false, NoEscape, [Pure])",
                                s2=None), "InvalidBounds"),
    ("unknown_effect", dict(s1="mk_step(1, Complete, false, false, false, NoEscape, [Unknown])"), "UnknownEffect"),
]


def bc_expr(over):
    a = dict(BC_BASE)
    a.update(over)
    steps = ", ".join(s for s in (a["s1"], a["s2"]) if s)
    return ("base_query(%s, %s, %s, %s, %s, %s, %s, %s, %s, [], false, %s, false, %s, [%s])"
            % (a["stmts"], a["tail"], a["limit"], a["bidx"], a["start"], a["end"], a["last"], a["kind"],
               a["root"], a["wroots"], a["ms"], steps))


def chain_borrow_cert():
    core = open(os.path.join(ROOT, "compiler", "src", "core", "borrow_cert_core.pion")).read()
    tpl = open(os.path.join(ROOT, "tests", "lean", "borrow_cert", "native_cases.pion.in")).read()
    if "@CASES@" not in tpl:
        raise SystemExit("mutations.py: native_cases.pion.in lost its @CASES@ marker")
    lines = ['pub fn main(world : World) -> Int {', '  report_case(world, "control", %s)' % bc_expr({})]
    for name, over, _ in BC_MUTANTS:
        lines.append('  report_case(world, "%s", %s)' % (name, bc_expr(over)))
    lines += ["  0", "}", ""]
    src = core + "\n" + tpl.replace("@CASES@", "\n".join(lines))
    pkg = os.path.join(WORK, "borrow_cert")
    write(os.path.join(pkg, "main.pion"), src)
    exe = os.path.join(WORK, "borrow_cert_mutants")
    rc, out = run([PIONC, "build", "-o", exe, os.path.join(pkg, "main.pion")], env=env_cas("bc"))
    if rc != 0:
        row("borrow_cert", "build runner", "exit 0", False, ("FAIL (setup)", out[-600:]))
        return
    rc, out = run([exe])
    got = dict(l.split(": ", 1) for l in out.splitlines() if ": " in l)
    ctl = got.get("control", "")
    row("borrow_cert", "control: approved certificate", "Approve", ctl == "Approve true",
        ctl if ctl == "Approve true" else ("FAIL (control rejected)", ctl or out), status="PASS (accepted)"
        if ctl == "Approve true" else None)
    for name, _, why in BC_MUTANTS:
        v = got.get(name, "<missing>")
        want = "Reject(%s) false" % why
        if v == want:
            row("borrow_cert", name, why, True, v)
        elif v.startswith("Approve"):
            row("borrow_cert", name, why, False, ("FAIL (accepted!)", v))
        else:
            row("borrow_cert", name, why, False, ("FAIL (wrong reason)", v))


# The control exercises all five sites in one program. Each mutant changes
# exactly one expression and must reach the Region diagnostic for that site.
REGION_CONTROL = """\
pub fn outward(m : Mutex[Array[Array[Int]]], out : Array[Array[Array[Int]]]) -> Unit {
  m.with_lock(fn(v) {
    let tmp : Array[Array[Int]] = []
    out.push(tmp)
    tmp.push([v[0].length()])
  })
}

pub fn inward(m : Mutex[Array[Array[Int]]]) -> Unit {
  let local = [1]
  let alias = local
  m.with_lock(fn(v) { v.push([alias.length()]) })
  ignore(local.length())
}

pub fn cutoff(m : Mutex[Array[Array[Int]]], sizes : Array[Int], out : Array[Array[Int]]) -> Unit {
  m.with_lock(fn(v) {
    sizes.push(v[0].length())
    out.push([v[0].length()])
  })
}

pub fn nested(a : Mutex[Array[Array[Int]]], b : Mutex[Array[Array[Int]]]) -> Unit {
  a.with_lock(fn(x) { b.with_lock(fn(y) { y.push([x[0].length()]) }) })
}

pub fn replace(m : Mutex[Array[Int]]) -> Array[Int] {
  m.replace_with(fn(q) { (q, [q.length()]) })
}
"""


def chain_region_cert():
    outward = "cannot store this non-Send value from a Mutex callback outside the lock"
    inward = "cannot put this non-Send value in a `Mutex`: value may be aliased"
    mutations = [
        ("outward_alias_chain", "tmp.push([v[0].length()])", "tmp.push(v[0])", outward),
        ("inward_aliased_local", "v.push([alias.length()])", "v.push(alias)", inward),
        ("send_cutoff_bypass", "out.push([v[0].length()])", "out.push(v[0])", outward),
        ("cross_lock_L1_to_L2", "y.push([x[0].length()])", "y.push(x[0])", inward),
        ("replace_with_dup_param", "(q, [q.length()])", "(q, q)", "replace_with"),
    ]
    path = os.path.join(WORK, "region_cert.pion")
    env = env_cas("region_cert")

    def check(src):
        write(path, src)
        rc, out = run([PIONC, "check", "--json", path], env=env)
        try:
            return rc, json.loads(out), out
        except json.JSONDecodeError:
            return rc, {}, out

    rc, result, out = check(REGION_CONTROL)
    ok = rc == 0 and result.get("ok") is True
    row("region_cert", "control: admitted stores", "check accepts", ok,
        "check accepted" if ok else ("FAIL (control rejected)", out), status="PASS (accepted)" if ok else None)
    for name, before, after, reason in mutations:
        rc, result, out = check(edit(REGION_CONTROL, before, after))
        ds = result.get("diagnostics", [])
        ok = rc == 1 and len(ds) == 1 and ds[0].get("code") == "E_NOT_SEND" and reason in ds[0].get("message", "")
        row("region_cert", name, "E_NOT_SEND: " + reason, ok,
            ds[0]["message"] if ok else ("FAIL (wrong reason)", out))


# ---------------------------------------------------------------- 4. extract-lean

LEAN_MUTANTS = [
    # name, old, new, theorem that must fail
    ("wrong_branch_result", "else if x > hi { hi }", "else if x > hi { x }", "Px.soundk.clamp.ref"),
    ("wrong_arithmetic_bound", "{ x / 2 }", "{ x / 2 + 1 }", "Px.soundk.half.ref"),
    ("wrong_index", "{ xs[0] }", "{ xs[1] }", "Px.soundk.first_or.ref"),
    ("call_that_panics", "xs.length() >= 2", "xs.length() >= 1", "Px.soundk.second_or.total"),
    ("wrong_comparison_boundary", "if x > 0 { 1 }", "if x >= 0 { 1 }", "Px.soundk.sign.ref"),
    ("lost_write", "  xs.push(v)\n  xs.push(v)\n", "  xs.push(v)\n", "Px.soundk.push_twice.ref"),
    ("wrong_loop_state", "s = s + x", "s = x", "Px.soundk.total.ref"),
    ("load_missing_mask", "((v & 0xFFFF_FFFFUL) >> 8) & 255UL", "(v & 0xFFFF_FFFFUL) >> 8", "Px.soundk.forward_b10.ref"),
    ("load_wrong_shift", "((v & 0xFFFF_FFFFUL) >> 8) & 255UL", "((v & 0xFFFF_FFFFUL) >> 16) & 255UL",
     "Px.soundk.forward_b10.ref"),
]


def extract(job):
    """The Lean text of one version of the kernels, its modules in the order of their imports."""
    name, src, _ = job
    pkg = os.path.join(WORK, "lean", name)
    write(os.path.join(pkg, "pion.toml"), open(os.path.join(HERE, "lean", "pion.toml")).read())
    write(os.path.join(pkg, "src", "lib.pion"), src)
    out_dir = os.path.join(pkg, "out")
    rc, out = run([PIONC, "extract-lean", "--json", "--out", out_dir, pkg], env=env_cas("lean_" + name))
    if rc != 0:
        raise RuntimeError(f"extract-lean {name} rc={rc}: {out}")
    seen, parts = set(), []

    def add(module):
        path = os.path.join(out_dir, *module.split(".")) + ".lean"
        if module in seen or not os.path.exists(path):
            return [module]
        seen.add(module)
        lines = open(path).read().splitlines()
        outside = [m for l in lines if l.startswith("import ") for m in add(l.split()[1]) if m not in seen]
        # each module opens a `noncomputable section`
        parts.append([l for l in lines if not l.startswith("import ")] + ["end"])
        return outside

    return add("Px.Soundk"), parts


def lean_batch(spec, jobs):
    """One Lean file with every job, and for each line of it (job, theorem)."""
    # Keep the knob for extraction. Lean elaborates the whole batch in one process.
    workers = max(1, int(os.environ.get("PION_MUTATION_JOBS", "2")))
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        extracted = list(pool.map(extract, jobs))
    imports = sorted({"PionLean.Refine", *(m for ms, _ in extracted for m in ms)})
    lines = ["import " + m for m in imports]
    locations = {}
    theorems = re.findall(r"^theorem (\S+)", spec, re.M)
    for i, ((name, _, _), (_, parts)) in enumerate(zip(jobs, extracted)):
        lines.append(f"namespace Case_{i}")
        for part in parts:
            for line in part:
                lines.append(line)
                locations[len(lines)] = (name, None)
        theorem = None
        for line in spec.splitlines():
            if match := re.match(r"theorem (\S+)", line):
                theorem = match[1]
            lines.append(line)
            locations[len(lines)] = (name, theorem)
        if i == 0:
            lines += [f"#print axioms {t}" for t in theorems]
        lines.append(f"end Case_{i}")
    return "\n".join(lines) + "\n", locations, theorems


def lean_cases(spec, jobs):
    text, locations, theorems = lean_batch(spec, jobs)
    lean_file = os.path.join(WORK, "AllLeanCases.lean")
    write(lean_file, text)
    if LEAN_PATH:
        env = dict(os.environ, LEAN_PATH=LEAN_PATH)
        if LEAN_LD_LIBRARY_PATH:
            env["LD_LIBRARY_PATH"] = LEAN_LD_LIBRARY_PATH
        if LEAN_DYLD_LIBRARY_PATH:
            env["DYLD_LIBRARY_PATH"] = LEAN_DYLD_LIBRARY_PATH
        cmd = ["lean", lean_file]
    else:
        env = None
        cmd = ["lake", "env", "lean", lean_file]
    rc, out = run(cmd, cwd=LEAN_PROJ, env=env)
    print(f"lean batch exited with {rc}", flush=True)
    if rc != 1:
        raise RuntimeError(f"unexpected Lean batch exit {rc}: {out}")
    errors = {}
    for match in re.finditer(r"(?m)^.*?:(\d+):\d+: error(?:\([^)]*\))?: (.*)", out):
        loc = locations.get(int(match[1]))
        if loc is None:
            raise RuntimeError(f"unmapped Lean diagnostic: {match[0]}")
        name, theorem = loc
        errors.setdefault(name, []).append((theorem, match[2]))
    printed = re.findall(r"^'Case_0\.(\S+)' (?:depends on axioms: \[([^\]]*)\]|does not depend on any axioms)", out, re.M)
    allowed = {"propext", "Classical.choice", "Quot.sound"}
    if len(printed) != len(theorems) or any(
            set(axioms.replace(",", " ").split()) - allowed for _, axioms in printed):
        raise RuntimeError(f"control axiom check failed: {out}")
    return errors


def chain_lean():
    base = open(os.path.join(HERE, "lean", "src", "lib.pion")).read()
    spec = open(os.path.join(HERE, "lean", "Spec.lean")).read()
    if not LEAN_PROJ:
        for name, _, _, thm in LEAN_MUTANTS:
            row("lean", name, "Lean rejects " + thm, True,
                "PION_SOUNDNESS_LEAN_PROJ not set (scripts/test-lean.sh Lake project)", status="SKIP (no Lean)")
        return
    jobs = [("control", base, None)] + [(n, edit(base, o, w), t) for n, o, w, t in LEAN_MUTANTS]
    errors = lean_cases(spec, jobs)
    control_errors = errors.get("control", [])
    row("lean", "control: Spec.lean proves the base", "0 errors", not control_errors,
        ("FAIL (control rejected)", str(control_errors)) if control_errors else "0 errors, axioms checked",
        status=None if control_errors else "PASS (accepted)")
    for name, _, expected in jobs[1:]:
        diagnostics = errors.get(name, [])
        if not diagnostics:
            row("lean", name, "Lean rejects " + expected, False, ("FAIL (accepted!)", "Spec.lean checks"))
        elif any(theorem != expected for theorem, _ in diagnostics):
            row("lean", name, "Lean rejects " + expected, False, ("FAIL (wrong reason)", str(diagnostics)))
        else:
            row("lean", name, "Lean rejects " + expected, True, expected + ": " + diagnostics[0][1])


def main():
    t0 = time.time()
    os.makedirs(WORK, exist_ok=True)
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, min(os.cpu_count() or 1, 8))) as pool:
        futs = [pool.submit(chain_qbe_tv), pool.submit(chain_qbe_contract), pool.submit(chain_borrow_cert),
                pool.submit(chain_region_cert), pool.submit(chain_lean)]
        for f in futs:
            f.result()
    order = {"qbe_tv": 0, "qbe -K": 1, "check_abi": 2, "borrow_cert": 3, "region_cert": 4, "lean": 5}
    ROWS.sort(key=lambda r: order[r[0]])
    w = [max(len(r[i]) for r in ROWS) for i in range(4)]
    for r in ROWS:
        print("%-*s  %-*s  %-*s  %-*s  %s" % (w[0], r[0], w[1], r[1], w[2], r[2], w[3], r[3], r[4][:110]))
    bad = [r for r in ROWS if r[3].startswith("FAIL")]
    rejected = [r for r in ROWS if r[3] == "PASS (rejected)"]
    skipped = [r for r in ROWS if r[3].startswith("SKIP")]
    controls = [r for r in ROWS if r[3] == "PASS (accepted)"]
    per = {}
    for r in rejected:
        key = {"qbe -K": "qbe_contract", "check_abi": "qbe_contract"}.get(r[0], r[0])
        per[key] = per.get(key, 0) + 1
    print("summary: %d mutants rejected (%s), %d controls accepted, %d skipped, %d failed, %.2fs"
          % (len(rejected), ", ".join("%s %d" % kv for kv in sorted(per.items())), len(controls), len(skipped),
             len(bad), time.time() - t0))
    chains = ["qbe_tv", "qbe_contract", "borrow_cert", "region_cert"] + (["lean"] if LEAN_PROJ else [])
    short = [k for k in chains if per.get(k, 0) < 5]
    if bad or short:
        if short:
            print("FAIL: fewer than 5 rejected mutants for %s" % short, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
