#!/usr/bin/env python3
"""Borrow certificate differential cases: the single source of truth.

usage: python3 gen_cases.py OUT_DIR

Writes, from the table below and the two templates next to this file:
  OUT_DIR/native_cases.pion   native_cases.pion.in + `main` (one `report_case` per case),
                              appended by scripts/test-lean.sh to
                              compiler/src/core/borrow_cert_core.pion and run natively;
  OUT_DIR/BorrowCertEval.lean Eval.lean.in + `main` (one `reportCase` per case), run on
                              the extracted Lean;
  OUT_DIR/expected.out        the verdict written in the table for every case, which
                              both outputs must equal (`diff -u`).
Nothing is generated into the repository.
"""
import os
import sys

REJECTS = ("InvalidBounds", "BudgetExceeded", "CoverageGap", "LastUseUncovered",
           "MissingRoot", "RootNotLive", "BorrowRebound", "UnretainedEscape",
           "UnknownEffect", "InvalidatedByObjRelease", "InvalidatedBySlotMove",
           "InvalidatedByFieldWrite", "InvalidatedByRootWrite")
MIN_CASES = 37

P = "Pure"


def S(pt, effs, cov="Complete", rb=False, mu=False, dr=False, esc=("NoEscape",)):
    """A step at point `pt` with effects `effs`."""
    return dict(pt=pt, effs=effs, cov=cov, rb=rb, mu=mu, dr=dr, esc=esc)


def Q(name, S_, tail, L, B, st, en, alu, kind, root, wf, wfo, wr, wro, ms, steps, expect):
    """A query (`max_steps` 16, `max_effs_per_step` 8, `max_watched` 8) and its verdict."""
    return dict(name=name, S=S_, tail=tail, L=L, B=B, st=st, en=en, alu=alu, kind=kind,
                root=root, wf=wf, wfo=wfo, wr=wr, wro=wro, ms=ms, steps=steps, expect=expect)


def E(n, *a):
    return (n,) + a


A = "Approve"


def R(r):
    assert r in REJECTS, r
    return "Reject(%s)" % r


def two(effs1, effs2=(E(P),)):
    return [S(1, effs1), S(2, list(effs2))]


BASE3 = dict(S_=3, tail=False, L=3, B=0, st=1, en=3, alu=2)


def q3(name, kind, root, steps, expect, wf=(), wfo=False, wr=(), wro=False, ms=2, **kw):
    """A three-statement block, borrow created at 0, interval [1, 3), last use at 2."""
    d = dict(BASE3)
    d.update(kw)
    return Q(name, d["S_"], d["tail"], d["L"], d["B"], d["st"], d["en"], d["alu"], kind, root,
             list(wf), wfo, list(wr), wro, ms, steps, expect)


FL = E("FieldOrLocal")
IM = E("Immortal")

cases = [
 Q('approve_arr_elem_survives_slot_move', 4, False, 4, 0, 1, 4, 3, E('ArrElemObj', 10), E('LocalOwned', 5, 4),
   [100], False, [200], False, 4,
   [S(1, [E(P), E('SlotMove', 10)]), S(2, [E('MapMut', 1), E('FieldWrite', 101)]), S(3, [E('RootWrite', 201)])], A),
 q3('reject_arr_slot_ptr_slot_move', E('ArrSlotPtr', 10), E('OuterOwned', 5), two([E('SlotMove', 10)]), R('InvalidatedBySlotMove')),
 q3('reject_arr_slot_ptr_slot_move_wildcard', E('ArrSlotPtr', 10), E('OuterOwned', 5), two([E('SlotMove', 0)]), R('InvalidatedBySlotMove')),
 q3('approve_arr_slot_ptr_other_type_slot_move', E('ArrSlotPtr', 10), E('OuterOwned', 5), two([E('SlotMove', 20)]), A),
 q3('reject_arr_elem_obj_release', E('ArrElemObj', 10), E('OuterOwned', 5), two([E('ObjRelease', 10)]), R('InvalidatedByObjRelease')),
 q3('reject_arr_slot_ptr_obj_release', E('ArrSlotPtr', 10), E('OuterOwned', 5), two([E('ObjRelease', 10)]), R('InvalidatedByObjRelease')),
 q3('reject_arr_elem_obj_release_wildcard', E('ArrElemObj', 10), E('OuterOwned', 5), two([E('ObjRelease', 0)]), R('InvalidatedByObjRelease')),
 q3('approve_arr_elem_other_type_release', E('ArrElemObj', 10), E('OuterOwned', 5), two([E('ObjRelease', 20)]), A),
 q3('approve_field_or_local_slot_and_release', FL, E('OuterOwned', 5), two([E('SlotMove', 0), E('ObjRelease', 0)]), A),
 Q('approve_derived_alias_tail', 3, True, 4, 0, 1, 4, 3, FL, E('OuterOwned', 7), [42], False, [99], False, 2,
   [S(1, [E(P)], esc=('DerivedAlias', 1, 3)), S(2, [E(P)], esc=('DerivedAlias', 1, 3)), S(3, [E(P)], esc=('RetainedEscape',))], A),
 q3('reject_derived_alias_budget', FL, E('OuterOwned', 7),
   [S(1, [E(P)], esc=('DerivedAlias', 1, 2)), S(2, [E(P)], esc=('DerivedAlias', 1, 2))], R('UnretainedEscape'), ms=1),
 q3('reject_derived_alias_zero_count', FL, E('OuterOwned', 7),
   [S(1, [E(P)], esc=('DerivedAlias', 0, 2)), S(2, [E(P)])], R('UnretainedEscape')),
 Q('reject_derived_alias_uncovered', 4, True, 5, 0, 1, 4, 3, FL, E('OuterOwned', 7), [], False, [], False, 2,
   [S(1, [E(P)], esc=('DerivedAlias', 1, 4)), S(2, [E(P)]), S(3, [E(P)])], R('LastUseUncovered')),
 q3('reject_derived_alias_before_creation', FL, E('OuterOwned', 7),
   [S(1, [E(P)]), S(2, [E(P)], esc=('DerivedAlias', 1, 1))], R('LastUseUncovered')),
 q3('approve_derived_alias_unused', FL, E('OuterOwned', 7),
   [S(1, [E(P)], esc=('DerivedAlias', 1, -1)), S(2, [E(P)])], A),
 q3('reject_unretained_escape', FL, IM, [S(1, [E(P)], esc=('Unretained',)), S(2, [E(P)])], R('UnretainedEscape')),
 q3('reject_unknown_effect', FL, IM, two([E('Unknown')]), R('UnknownEffect')),
 q3('reject_field_write', FL, IM, two([E('FieldWrite', 42)]), R('InvalidatedByFieldWrite'), wf=[42]),
 q3('reject_field_write_wildcard', FL, IM, two([E('FieldWrite', 0)]), R('InvalidatedByFieldWrite'), wf=[42]),
 q3('reject_root_write_primary', FL, E('OuterOwned', 7), two([E('RootWrite', 7)]), R('InvalidatedByRootWrite')),
 q3('reject_root_write_watched', FL, IM, two([E('RootWrite', 99)]), R('InvalidatedByRootWrite'), wr=[99]),
 q3('approve_root_write_other', FL, E('OuterOwned', 7), two([E('RootWrite', 8)]), A, wr=[99]),
 q3('reject_root_not_live', FL, E('LocalOwned', 5, 2), two([E(P)]), R('RootNotLive')),
 q3('reject_root_early_drop', FL, E('OuterOwned', 5), [S(1, [E(P)], dr=True), S(2, [E(P)])], R('RootNotLive')),
 q3('reject_borrow_rebind', FL, E('OuterOwned', 5), [S(1, [E(P)], rb=True), S(2, [E(P)])], R('BorrowRebound')),
 q3('reject_borrow_mut_use', FL, E('OuterOwned', 5), [S(1, [E(P)], mu=True), S(2, [E(P)])], R('BorrowRebound')),
 q3('reject_coverage_incomplete', FL, E('OuterOwned', 5), [S(1, [E(P)], cov='Incomplete'), S(2, [E(P)])], R('CoverageGap')),
 q3('reject_coverage_point_gap', FL, E('OuterOwned', 5), [S(1, [E(P)]), S(3, [E(P)])], R('CoverageGap')),
 q3('reject_coverage_short', FL, E('OuterOwned', 5), [S(1, [E(P)])], R('CoverageGap')),
 q3('reject_missing_root', FL, E('Missing'), two([E(P)]), R('MissingRoot')),
 q3('reject_outer_root_nonpositive', FL, E('OuterOwned', 0), two([E(P)]), R('MissingRoot')),
 q3('reject_watched_overflow', FL, IM, two([E(P)]), R('BudgetExceeded'), wfo=True),
 q3('reject_effect_budget', FL, IM, two([E(P)] * 9), R('BudgetExceeded')),
 Q('reject_last_use_uncovered', 4, False, 4, 0, 1, 3, 3, FL, IM, [], False, [], False, 2,
   [S(1, [E(P)]), S(2, [E(P)])], R('LastUseUncovered')),
 q3('approve_empty_interval', FL, IM, [], A, en=1, alu=-1),
 Q('reject_invalid_start', 4, False, 4, 0, 2, 4, 3, FL, IM, [], False, [], False, 2,
   [S(2, [E(P)]), S(3, [E(P)])], R('InvalidBounds')),
 q3('reject_invalid_limit', FL, IM, two([E(P)]), R('InvalidBounds'), L=5, S_=4, tail=False),
]



def pion_ctor(t):
    return t[0] if len(t) == 1 else "%s(%s)" % (t[0], ", ".join(str(x) for x in t[1:]))


def lean_int(x):
    return "(i %d)" % x if x >= 0 else "(i (%d))" % x


def lean_ctor(t):
    return "." + t[0] if len(t) == 1 else "(.%s %s)" % (t[0], " ".join(lean_int(x) for x in t[1:]))


def b(x):
    return "true" if x else "false"


def pion_case(c):
    steps = ",\n".join("        mk_step(%d, %s, %s, %s, %s, %s, [%s])" % (
        s["pt"], s["cov"], b(s["rb"]), b(s["mu"]), b(s["dr"]), pion_ctor(s["esc"]),
        ", ".join(pion_ctor(e) for e in s["effs"])) for s in c["steps"])
    steps = "[\n%s,\n      ]" % steps if steps else "[]"
    args = [str(c["S"]), b(c["tail"]), str(c["L"]), str(c["B"]), str(c["st"]), str(c["en"]),
            str(c["alu"]), pion_ctor(c["kind"]), pion_ctor(c["root"]),
            "[%s]" % ", ".join(map(str, c["wf"])), b(c["wfo"]),
            "[%s]" % ", ".join(map(str, c["wr"])), b(c["wro"]), str(c["ms"]), steps]
    return ("  report_case(\n    world,\n    \"%s\",\n    base_query(\n%s    ),\n  )\n"
            % (c["name"], "".join("      %s,\n" % a for a in args)))


def lean_case(c):
    steps = "\n      , ".join("mkStep %d .%s %s %s %s %s [%s]" % (
        s["pt"], s["cov"], b(s["rb"]), b(s["mu"]), b(s["dr"]), lean_ctor(s["esc"]),
        ", ".join(lean_ctor(e) for e in s["effs"])) for s in c["steps"])
    steps = "[ %s ]" % steps if steps else "[]"

    def il(l):
        return "[%s]" % ", ".join(map(str, l))
    alu = "(%d)" % c["alu"] if c["alu"] < 0 else str(c["alu"])
    return ("  reportCase \"%s\" <|\n    baseQuery %d %s %d %d %d %d %s %s %s\n"
            "      %s %s %s %s %d\n      %s\n"
            % (c["name"], c["S"], b(c["tail"]), c["L"], c["B"], c["st"], c["en"], alu,
               lean_ctor(c["kind"]), lean_ctor(c["root"]), il(c["wf"]), b(c["wfo"]),
               il(c["wr"]), b(c["wro"]), c["ms"], steps))


def check_table():
    names = [c["name"] for c in cases]
    if len(names) < MIN_CASES:
        sys.exit("FAIL: only %d borrow certificate cases (at least %d)" % (len(names), MIN_CASES))
    if len(set(names)) != len(names):
        sys.exit("FAIL: duplicate borrow certificate case names")
    for n in names:
        if not n or not all(ch.islower() or ch.isdigit() or ch == "_" for ch in n):
            sys.exit("FAIL: bad case name %r" % n)
    seen = {c["expect"] for c in cases}
    missing = [r for r in REJECTS if R(r) not in seen]
    if missing or A not in seen:
        sys.exit("FAIL: verdicts not covered: %s" % ", ".join(missing + ([] if A in seen else [A])))


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: gen_cases.py OUT_DIR")
    out = sys.argv[1]
    here = os.path.dirname(os.path.abspath(__file__))
    check_table()
    os.makedirs(out, exist_ok=True)
    jobs = (("native_cases.pion.in", "native_cases.pion",
             "pub fn main(world : World) -> Int {\n%s  0\n}" % "\n".join(pion_case(c) for c in cases)),
            ("Eval.lean.in", "BorrowCertEval.lean",
             "def main : IO Unit := do\n%s" % "\n".join(lean_case(c) for c in cases)))
    for tmpl, dst, body in jobs:
        with open(os.path.join(here, tmpl), encoding="utf-8") as f:
            text = f.read()
        if text.count("@CASES@\n") != 1:
            sys.exit("FAIL: %s must hold one @CASES@ line" % tmpl)
        with open(os.path.join(out, dst), "w", encoding="utf-8") as f:
            f.write(text.replace("@CASES@\n", body + "\n"))
    with open(os.path.join(out, "expected.out"), "w", encoding="utf-8") as f:
        for c in cases:
            f.write("%s: %s %s\n" % (c["name"], c["expect"], b(c["expect"] == A)))
    print("borrow_cert cases: %d (%d verdicts)" % (len(cases), len({c["expect"] for c in cases})))


if __name__ == "__main__":
    main()
