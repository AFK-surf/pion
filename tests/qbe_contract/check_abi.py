#!/usr/bin/env python3
"""K1(b): ABI check of the frames QBE really emits (tests/qbe_contract/run.sh).

usage: check_abi.py <qbe> <fixture.ssa> [--self-test] <target>...

For every target, compiles the fixture's function `k1b` twice, through the
text emitter (`qbe -t T`) and through the object writer (`qbe -t T --obj`,
amd64/elf.c and arm64/macho.c, which encode frames on their own), then:

  text   the prologue saves every callee-saved register the body uses (the
         platform ABI below, not QBE's tables), every epilogue restores
         exactly that set from the cells it was saved to (amd64 pops in the
         reverse order of the pushes), and on Windows a frame of 4 KB or more
         is probed page by page down to the size it allocates (arm64_win probes
         every page including the final page before moving sp; amd64_win probes
         every intermediate 4 KB page before `subq $fsz, %rsp` and touches the
         final page `(%rsp)` right after `subq`, within one guard page);
  object the function starts with the prologue of the text encoded (including
         exact branch displacements in the probe loop), and every epilogue of
         the text appears encoded in it.

The fixture keeps enough values live across a call and allocates 8 KB, so
an empty check fails (at least 5 integer and, where the ABI has some, 3
floating-point callee-saved registers, 8 KB of frame).

--self-test also feeds the check mutants of each passing pair (a save or a
restore dropped, a restore from another cell, pops out of order, a page probe
dropped or a probe bound short of the frame, a byte of the object's prologue or
epilogue changed): every one must be rejected."""

import re
import struct
import subprocess
import sys
import tempfile
import os

FN = "k1b"

ABI = {
    "amd64_sysv": dict(arch="amd64", win=False,
                       gp={"rbx", "r12", "r13", "r14", "r15"}, fp=set()),
    "amd64_win": dict(arch="amd64", win=True,
                      gp={"rbx", "rsi", "rdi", "r12", "r13", "r14", "r15"},
                      fp={"xmm%d" % n for n in range(6, 16)}),
    "arm64": dict(arch="arm64", win=False,
                  gp={"x%d" % n for n in range(19, 29)},
                  fp={"d%d" % n for n in range(8, 16)}),
    "arm64_win": dict(arch="arm64", win=True,
                      gp={"x%d" % n for n in range(19, 29)},
                      fp={"d%d" % n for n in range(8, 16)}),
}


class Fail(Exception):
    pass


# ---------------------------------------------------------------- amd64

A64 = ["rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi",
       "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15"]
A32 = {"eax": "rax", "ecx": "rcx", "edx": "rdx", "ebx": "rbx", "esp": "rsp",
       "ebp": "rbp", "esi": "rsi", "edi": "rdi", "ax": "rax", "cx": "rcx",
       "dx": "rdx", "bx": "rbx", "sp": "rsp", "bp": "rbp", "si": "rsi",
       "di": "rdi", "al": "rax", "cl": "rcx", "dl": "rdx", "bl": "rbx",
       "spl": "rsp", "bpl": "rbp", "sil": "rsi", "dil": "rdi"}


def amd64_reg(name):
    n = name.lstrip("%")
    if n in A64:
        return n
    if n in A32:
        return A32[n]
    m = re.fullmatch(r"(r(?:8|9|1[0-5]))[dwb]", n)
    if m:
        return m.group(1)
    m = re.fullmatch(r"xmm(\d+)", n)
    if m:
        return n
    return None


def amd64_regs_in(line):
    out = set()
    for tok in re.findall(r"%([a-z0-9]+)", line):
        r = amd64_reg(tok)
        if r:
            out.add(r)
    return out


def rex(w=0, r=0, x=0, b=0, force=False):
    v = 0x40 | (w << 3) | (r << 2) | (x << 1) | b
    return bytes([v]) if (v != 0x40 or force) else b""


def mem_forms(regf, base, disp):
    """ModRM (+SIB) + displacement alternatives for [base + disp]."""
    b = A64.index(base)
    out = []
    sib = b"\x24" if (b & 7) == 4 else b""
    if disp == 0 and (b & 7) != 5:
        out.append(bytes([((regf & 7) << 3) | (b & 7)]) + sib)
    if -128 <= disp <= 127:
        out.append(bytes([0x40 | ((regf & 7) << 3) | (b & 7)]) + sib + struct.pack("<b", disp))
    out.append(bytes([0x80 | ((regf & 7) << 3) | (b & 7)]) + sib + struct.pack("<i", disp))
    return out


def alt(*seqs):
    """bytes regex alternation of fixed byte strings"""
    return "(?:" + "|".join(re.escape(s).decode("latin1") if isinstance(s, bytes) else s for s in seqs) + ")"


def lit(b):
    return re.escape(b).decode("latin1")


def amd64_rr(op_mr, op_rm, src, dst):
    s, d = A64.index(src), A64.index(dst)
    f1 = rex(1, s >> 3, 0, d >> 3) + bytes([op_mr, 0xC0 | ((s & 7) << 3) | (d & 7)])
    f2 = rex(1, d >> 3, 0, s >> 3) + bytes([op_rm, 0xC0 | ((d & 7) << 3) | (s & 7)])
    return alt(f1, f2)


def amd64_imm(ext, dst, n):
    d = A64.index(dst)
    out = []
    if -128 <= n <= 127:
        out.append(rex(1, 0, 0, d >> 3) + bytes([0x83, 0xC0 | (ext << 3) | (d & 7)]) + struct.pack("<b", n))
    out.append(rex(1, 0, 0, d >> 3) + bytes([0x81, 0xC0 | (ext << 3) | (d & 7)]) + struct.pack("<i", n))
    return alt(*out)


def amd64_memimm(ext, base, disp, n):
    b = A64.index(base)
    out = []
    for m in mem_forms(ext, base, disp):
        if -128 <= n <= 127:
            out.append(rex(1, 0, 0, b >> 3) + b"\x83" + m + struct.pack("<b", n))
        out.append(rex(1, 0, 0, b >> 3) + b"\x81" + m + struct.pack("<i", n))
    return alt(*out)


def parse_mem(s):
    m = re.fullmatch(r"(-?\d*)\(%(\w+)\)", s.strip())
    if not m:
        return None
    return (int(m.group(1)) if m.group(1) not in ("", "-") else 0), m.group(2)


def amd64_encode(ins):
    """Regex (bytes as latin1 str) for one frame instruction, else None."""
    m = re.fullmatch(r"(\w+)\s*(.*)", ins)
    op, rest = m.group(1), m.group(2)
    args = [a.strip() for a in re.split(r",(?![^()]*\))", rest)] if rest else []
    if op == "endbr64" and not args:
        return lit(b"\xf3\x0f\x1e\xfa")
    if op == "ret" and not args:
        return lit(b"\xc3")
    if op == "leave" and not args:
        return lit(b"\xc9")
    if op in ("pushq", "popq") and len(args) == 1 and amd64_reg(args[0]) in A64:
        r = A64.index(amd64_reg(args[0]))
        return lit(rex(0, 0, 0, r >> 3) + bytes([(0x50 if op == "pushq" else 0x58) + (r & 7)]))
    if op == "movq" and len(args) == 2 and all(a.startswith("%") for a in args):
        s, d = amd64_reg(args[0]), amd64_reg(args[1])
        if {s, d} <= {"rsp", "rbp", "r11"} and "rsp" in (s, d):
            return amd64_rr(0x89, 0x8B, s, d)
        return None
    if op == "cmpq" and args == ["%r10", "%r11"]:
        return amd64_rr(0x39, 0x3B, "r10", "r11")
    if op in ("subq", "addq") and len(args) == 2 and args[0].startswith("$") and args[1] in ("%rsp", "%r11"):
        return amd64_imm(5 if op == "subq" else 0, args[1][1:], int(args[0][1:], 0))
    if op == "orq" and len(args) == 2 and args[0] == "$0":
        pm = parse_mem(args[1])
        if pm and pm[1] in ("rsp", "r11"):
            return amd64_memimm(1, pm[1], pm[0], 0)
        return None
    if op == "leaq" and len(args) == 2:
        pm = parse_mem(args[0])
        d = amd64_reg(args[1])
        if pm and (pm[1], d) in (("rbp", "rsp"), ("rsp", "r10")):
            di = A64.index(d)
            return alt(*[rex(1, di >> 3, 0, A64.index(pm[1]) >> 3) + b"\x8d" + mf
                         for mf in mem_forms(di, pm[1], pm[0])])
        return None
    if op == "movups" and len(args) == 2:
        if args[0].startswith("%xmm"):
            x, pm, opc = int(args[0][4:]), parse_mem(args[1]), b"\x11"
        elif args[1].startswith("%xmm"):
            x, pm, opc = int(args[1][4:]), parse_mem(args[0]), b"\x10"
        else:
            return None
        if not pm or pm[1] not in ("rsp", "rbp"):
            return None
        return alt(*[rex(0, x >> 3, 0, 0) + b"\x0f" + opc + mf for mf in mem_forms(x, pm[1], pm[0])])
    if op in ("jbe", "jmp") and len(args) == 1 and not args[0].startswith("*"):
        return None  # branches: only inside the probe loop, see frame_ins
    return None


# ---------------------------------------------------------------- arm64

def a64_reg(tok):
    """Register alias folding for body-usage collection (a64_regs_in only):
    x19 / w19 -> x19, d8 / s8 / q8 / v8 -> d8, sp, xzr"""
    tok = tok.strip().lower()
    if tok in ("sp", "xzr", "wzr"):
        return {"wzr": "xzr"}.get(tok, tok)
    if tok in ("fp", "lr"):
        return {"fp": "x29", "lr": "x30"}[tok]
    m = re.fullmatch(r"([xw])(\d+)", tok)
    if m:
        return "x" + m.group(2)
    m = re.fullmatch(r"([dsqvbh])(\d+)(?:\.\w+)?", tok)
    if m:
        return "d" + m.group(2)
    return None


def a64_reg64(tok):
    """Strict 64-bit register parser for frame save/restore & encoding:
    only x0..x30 / fp / lr / sp / xzr and d0..d31 are accepted."""
    tok = tok.strip().lower()
    if tok in ("sp", "xzr"):
        return tok
    if tok in ("fp", "lr"):
        return {"fp": "x29", "lr": "x30"}[tok]
    m = re.fullmatch(r"x(\d+)", tok)
    if m and int(m.group(1)) <= 30:
        return "x" + m.group(1)
    m = re.fullmatch(r"d(\d+)", tok)
    if m and int(m.group(1)) <= 31:
        return "d" + m.group(1)
    return None


def a64_regs_in(line):
    out = set()
    body = re.sub(r"^\S+", "", line)
    for tok in re.findall(r"\b([xwdsqv]\d{1,2})\b", body):
        r = a64_reg(tok)
        if r:
            out.add(r)
    return out


def rn(r):
    if r in ("sp", "xzr"):
        return 31
    return int(r[1:])


def a64_encode(ins):
    """[(value, mask)] for one frame instruction, else None."""
    s = ins.replace("#", "").replace("\t", " ")
    s = re.sub(r"\s+", " ", s).strip()
    m = re.fullmatch(r"(\S+) ?(.*)", s)
    op, rest = m.group(1), m.group(2)
    if op == "hint" and rest == "34":
        return [(0xD503245F, ~0)]
    if op == "ret" and rest == "":
        return [(0xD65F03C0, ~0)]
    if op in ("b.ls", "b"):
        return None
    # stp / ldp / str / ldr with [base, off], [base, off]!, [base], off
    m = re.fullmatch(r"(stp|ldp) (\w+), (\w+), \[(\w+)(?:, (-?\d+))?\](!?)(?:, (-?\d+))?", rest and op + " " + rest)
    if m:
        ld = m.group(1) == "ldp"
        t1, t2, base = a64_reg64(m.group(2)), a64_reg64(m.group(3)), a64_reg64(m.group(4))
        if None in (t1, t2, base) or "sp" in (t1, t2) or t1[0] != t2[0]:
            return None
        fp = t1[0] == "d"
        if m.group(7) is not None:
            mode, off = 0x00800000, int(m.group(7))  # post-index
        elif m.group(6):
            mode, off = 0x01800000, int(m.group(5) or 0)  # pre-index
        else:
            mode, off = 0x01000000, int(m.group(5) or 0)  # signed offset
        if off % 8:
            return None
        base_op = (0x6C000000 if fp else 0xA8000000) | mode | (0x00400000 if ld else 0)
        return [(base_op | ((off // 8) & 0x7F) << 15 | rn(t2) << 10 | rn(base) << 5 | rn(t1), ~0)]
    m = re.fullmatch(r"(str|ldr) (\w+), \[(\w+)(?:, (-?\d+))?\]", op + " " + rest)
    if m:
        ld = m.group(1) == "ldr"
        t, base = a64_reg64(m.group(2)), a64_reg64(m.group(3))
        off = int(m.group(4) or 0)
        if None in (t, base) or t == "sp" or off < 0 or off % 8:
            return None
        fp = t[0] == "d"
        base_op = (0xFD000000 if fp else 0xF9000000) | (0x00400000 if ld else 0)
        return [(base_op | (off // 8) << 10 | rn(base) << 5 | rn(t), ~0)]
    m = re.fullmatch(r"(sub|add) (\w+), (\w+), (\d+)(?:, lsl 12)?", op + " " + rest)
    if m:
        d, n_, imm = a64_reg64(m.group(2)), a64_reg64(m.group(3)), int(m.group(4))
        sh = 1 if rest.endswith("lsl 12") else 0
        if None in (d, n_) or imm > 4095:
            return None
        base_op = 0xD1000000 if m.group(1) == "sub" else 0x91000000
        return [(base_op | sh << 22 | imm << 10 | rn(n_) << 5 | rn(d), ~0)]
    m = re.fullmatch(r"(sub|add) (\w+), (\w+), (x\d+)", op + " " + rest)
    if m:
        d, n_, mreg = a64_reg64(m.group(2)), a64_reg64(m.group(3)), a64_reg64(m.group(4))
        if None in (d, n_, mreg) or "sp" not in (d, n_):
            return None
        base_op = 0xCB206000 if m.group(1) == "sub" else 0x8B206000
        return [(base_op | rn(mreg) << 16 | rn(n_) << 5 | rn(d), ~0)]
    m = re.fullmatch(r"mov (\w+), (\w+)", op + " " + rest)
    if m and "sp" in (a64_reg64(m.group(1)), a64_reg64(m.group(2))):
        d, n_ = a64_reg64(m.group(1)), a64_reg64(m.group(2))
        if None in (d, n_) or "xzr" in (d, n_):
            return None
        return [(0x91000000 | rn(n_) << 5 | rn(d), ~0)]
    m = re.fullmatch(r"mov x16, (\d+)", op + " " + rest)
    if m and int(m.group(1)) <= 0xFFFF:
        return [(0xD2800000 | int(m.group(1)) << 5 | 16, ~0)]
    m = re.fullmatch(r"movk x16, (\d+), lsl 16", op + " " + rest)
    if m and int(m.group(1)) <= 0xFFFF:
        return [(0xF2A00000 | int(m.group(1)) << 5 | 16, ~0)]
    m = re.fullmatch(r"cmp x17, x16", op + " " + rest)
    if m:
        return [(0xEB000000 | 16 << 16 | 17 << 5 | 31, ~0)]
    return None


def a64_branch_exact(op, delta_words):
    if op == "b.ls":
        if not -(1 << 18) <= delta_words < (1 << 18):
            raise Fail("arm64 b.ls displacement out of range: %d" % delta_words)
        return [(0x54000009 | ((delta_words & 0x7FFFF) << 5), ~0)]
    if not -(1 << 25) <= delta_words < (1 << 25):
        raise Fail("arm64 b displacement out of range: %d" % delta_words)
    return [(0x14000000 | (delta_words & 0x3FFFFFF), ~0)]


# ---------------------------------------------------------------- text

def fn_lines(text):
    lines = text.splitlines()
    start = None
    for k, l in enumerate(lines):
        if re.fullmatch(r"_?%s:" % FN, l.strip()):
            start = k + 1
            break
    if start is None:
        raise Fail("function %s not found in the text output" % FN)
    out = []
    for l in lines[start:]:
        t = l.strip()
        if t.startswith("/* end function"):
            break
        if t.startswith(".type") or t.startswith(".size") or t.startswith(".section .pdata"):
            break
        t = re.sub(r"\s*(//|/\*).*$", "", t)
        if not t or (t.startswith(".") and not t.endswith(":")):
            continue
        out.append(t)
    return out


def is_label(l):
    return l.endswith(":")


def frame_ins(arch, l):
    """encoding of a frame instruction, None for any other line"""
    if is_label(l):
        return None
    op = l.split()[0]
    if arch == "amd64":
        if op in ("jbe", "jmp"):
            return ("branch", op)
        e = amd64_encode(l)
    else:
        if op in ("b.ls", "b"):
            return ("branch", op)
        e = a64_encode(l)
    return e


def split_frame(arch, lines):
    """prologue lines, [epilogue lines], body lines"""
    k = 0
    pro = []
    in_probe = False
    while k < len(lines):
        l = lines[k]
        if is_label(l):
            if "probe" in l or "chkstk" in l:
                in_probe = True
                pro.append(l)
                k += 1
                continue
            break
        e = frame_ins(arch, l)
        if e is None or (isinstance(e, tuple) and not in_probe):
            break
        pro.append(l)
        k += 1
    body_start = k
    epis = []
    used_epi = set()
    for j, l in enumerate(lines):
        if l.split()[0] != "ret" or j < body_start:
            continue
        a = j
        while a - 1 >= body_start and not is_label(lines[a - 1]) \
                and frame_ins(arch, lines[a - 1]) is not None \
                and not isinstance(frame_ins(arch, lines[a - 1]), tuple):
            a -= 1
        epis.append(lines[a:j + 1])
        used_epi.update(range(a, j + 1))
    body = [l for j, l in enumerate(lines) if j >= body_start and j not in used_epi and not is_label(l)]
    return pro, epis, body


def saves(arch, abi, lines, load, init_sp=0, init_fp=None):
    """Symbolically execute every frame instruction against entry SP = 0.

    Tracks `regs[r] = ("sp", off)` or `("const", imm)` fail-closed: no frame
    instruction is silently skipped, and SP must remain a known `("sp", int)`
    after every step. Returns `([(reg, lo, hi, kind)], end_sp, end_fp)`."""
    sp_reg = "rsp" if arch == "amd64" else "sp"
    fp_reg = "rbp" if arch == "amd64" else "x29"
    regs = {sp_reg: ("sp", init_sp)}
    if init_fp is not None:
        regs[fp_reg] = ("sp", init_fp)
    out = []

    def require_sp_val(r, ins):
        v = regs.get(r)
        if not (isinstance(v, tuple) and v[0] == "sp"):
            raise Fail("register %s has unknown SP-relative value in %r" % (r, ins))
        return v[1]

    for l in lines:
        if is_label(l):
            continue
        op = l.split()[0]
        if arch == "amd64":
            args = [a.strip() for a in re.split(r",(?![^()]*\))", l[len(op):])] if l[len(op):].strip() else []
            if op in ("endbr64", "ret") and not args:
                pass
            elif op == "orq" and len(args) == 2 and args[0] == "$0" and parse_mem(args[1]) and parse_mem(args[1])[1] in ("rsp", "r11"):
                pass
            elif op == "cmpq" and args == ["%r10", "%r11"]:
                pass
            elif op == "jbe" and len(args) == 1:
                pass
            elif op == "jmp" and len(args) == 1:
                regs = {k: v for k, v in regs.items() if k in (sp_reg, fp_reg)}
            elif op == "pushq" and len(args) == 1 and amd64_reg(args[0]) in A64:
                if load:
                    raise Fail("unexpected pushq in epilogue: %r" % l)
                r = amd64_reg(args[0])
                spv = require_sp_val("rsp", l) - 8
                regs["rsp"] = ("sp", spv)
                out.append((r, spv, spv + 8, "push"))
            elif op == "popq" and len(args) == 1 and amd64_reg(args[0]) in A64:
                if not load:
                    raise Fail("unexpected popq in prologue: %r" % l)
                r = amd64_reg(args[0])
                spv = require_sp_val("rsp", l)
                out.append((r, spv, spv + 8, "push"))
                regs["rsp"] = ("sp", spv + 8)
                regs.pop(r, None)
            elif op == "leave" and not args:
                if not load:
                    raise Fail("unexpected leave in prologue: %r" % l)
                fpv = require_sp_val("rbp", l)
                out.append(("rbp", fpv, fpv + 8, "push"))
                regs["rsp"] = ("sp", fpv + 8)
                regs.pop("rbp", None)
            elif op == "movq" and len(args) == 2 and all(a.startswith("%") for a in args):
                s, d = amd64_reg(args[0]), amd64_reg(args[1])
                if s is None or d is None:
                    raise Fail("unhandled amd64 movq: %r" % l)
                if s in regs:
                    regs[d] = regs[s]
                else:
                    regs.pop(d, None)
            elif op in ("subq", "addq") and len(args) == 2 and args[0].startswith("$") and args[1].startswith("%"):
                d = amd64_reg(args[1])
                imm = int(args[0][1:], 0)
                delta = imm if op == "addq" else -imm
                cur = regs.get(d)
                if cur is not None:
                    regs[d] = (cur[0], cur[1] + delta)
                else:
                    regs.pop(d, None)
            elif op == "leaq" and len(args) == 2 and args[1].startswith("%"):
                pm = parse_mem(args[0])
                d = amd64_reg(args[1])
                if not pm or d is None:
                    raise Fail("unhandled amd64 leaq: %r" % l)
                cur = regs.get(pm[1])
                if cur is not None and cur[0] == "sp":
                    regs[d] = ("sp", cur[1] + pm[0])
                else:
                    regs.pop(d, None)
            elif op == "movups" and len(args) == 2:
                if args[0].startswith("%xmm"):
                    if load:
                        raise Fail("unexpected movups store in epilogue: %r" % l)
                    pm = parse_mem(args[1])
                    if not pm:
                        raise Fail("unhandled amd64 movups: %r" % l)
                    bv = require_sp_val(pm[1], l)
                    addr = bv + pm[0]
                    out.append((args[0][1:], addr, addr + 16, "slot"))
                elif args[1].startswith("%xmm"):
                    if not load:
                        raise Fail("unexpected movups load in prologue: %r" % l)
                    pm = parse_mem(args[0])
                    if not pm:
                        raise Fail("unhandled amd64 movups: %r" % l)
                    bv = require_sp_val(pm[1], l)
                    addr = bv + pm[0]
                    out.append((args[1][1:], addr, addr + 16, "slot"))
                    regs.pop(args[1][1:], None)
                else:
                    raise Fail("unhandled amd64 movups: %r" % l)
            else:
                raise Fail("unhandled amd64 frame instruction: %r" % l)
        else:
            s = re.sub(r"\s+", " ", l.replace("#", "").replace("\t", " ")).strip()
            if s in ("hint 34", "ret", "cmp x17, x16"):
                pass
            elif re.fullmatch(r"ldr xzr, \[(\w+)(?:, (-?\d+))?\]", s):
                pass
            elif re.fullmatch(r"b\.ls \S+", s):
                pass
            elif re.fullmatch(r"b \S+", s):
                regs = {k: v for k, v in regs.items() if k in (sp_reg, fp_reg)}
            elif re.fullmatch(r"mov (\w+), (\d+)", s):
                m = re.fullmatch(r"mov (\w+), (\d+)", s)
                d = a64_reg64(m.group(1))
                if d is None or d == "sp":
                    raise Fail("unhandled arm64 mov imm: %r" % l)
                regs[d] = ("const", int(m.group(2)))
            elif re.fullmatch(r"movk (\w+), (\d+), lsl 16", s):
                m = re.fullmatch(r"movk (\w+), (\d+), lsl 16", s)
                d = a64_reg64(m.group(1))
                if d is None or d == "sp":
                    raise Fail("unhandled arm64 movk: %r" % l)
                cur = regs.get(d)
                if cur is not None and cur[0] == "const":
                    regs[d] = ("const", (cur[1] & ~(0xFFFF << 16)) | (int(m.group(2)) << 16))
                else:
                    regs.pop(d, None)
            elif re.fullmatch(r"mov (\w+), (\w+)", s):
                m = re.fullmatch(r"mov (\w+), (\w+)", s)
                d, src = a64_reg64(m.group(1)), a64_reg64(m.group(2))
                if None in (d, src) or {"sp", "xzr"} == {d, src}:
                    raise Fail("unhandled arm64 mov reg: %r" % l)
                if src in regs:
                    regs[d] = regs[src]
                else:
                    regs.pop(d, None)
            elif re.fullmatch(r"(sub|add) (\w+), (\w+), (\d+)(?:, lsl 12)?", s):
                m = re.fullmatch(r"(sub|add) (\w+), (\w+), (\d+)(?:, lsl 12)?", s)
                d, n_ = a64_reg64(m.group(2)), a64_reg64(m.group(3))
                if None in (d, n_):
                    raise Fail("unhandled arm64 add/sub imm: %r" % l)
                val = int(m.group(4)) << (12 if s.endswith("lsl 12") else 0)
                delta = val if m.group(1) == "add" else -val
                cur = regs.get(n_)
                if cur is not None:
                    regs[d] = (cur[0], cur[1] + delta)
                else:
                    regs.pop(d, None)
            elif re.fullmatch(r"(sub|add) (\w+), (\w+), (\w+)", s):
                m = re.fullmatch(r"(sub|add) (\w+), (\w+), (\w+)", s)
                d, n_, mreg = a64_reg64(m.group(2)), a64_reg64(m.group(3)), a64_reg64(m.group(4))
                if None in (d, n_, mreg):
                    raise Fail("unhandled arm64 add/sub reg: %r" % l)
                cn, cm = regs.get(n_), regs.get(mreg)
                if cn is not None and cn[0] == "sp" and cm is not None and cm[0] == "const":
                    delta = cm[1] if m.group(1) == "add" else -cm[1]
                    regs[d] = ("sp", cn[1] + delta)
                else:
                    regs.pop(d, None)
            elif re.fullmatch(r"(stp|ldp) (\w+), (\w+), \[(\w+)(?:, (-?\d+))?\](!?)(?:, (-?\d+))?", s):
                m = re.fullmatch(r"(stp|ldp) (\w+), (\w+), \[(\w+)(?:, (-?\d+))?\](!?)(?:, (-?\d+))?", s)
                is_ld = m.group(1) == "ldp"
                if is_ld != load:
                    raise Fail("unexpected %s in %s: %r" % (m.group(1), "epilogue" if load else "prologue", l))
                r1, r2, base = a64_reg64(m.group(2)), a64_reg64(m.group(3)), a64_reg64(m.group(4))
                if None in (r1, r2, base) or "sp" in (r1, r2):
                    raise Fail("unhandled arm64 %s: %r" % (m.group(1), l))
                bv = require_sp_val(base, l)
                pre = bool(m.group(6))
                post = int(m.group(7)) if m.group(7) is not None else None
                off = int(m.group(5) or 0)
                if pre:
                    bv += off
                    regs[base] = ("sp", bv)
                    base_addr = bv
                elif post is not None:
                    base_addr = bv
                else:
                    base_addr = bv + off
                for k, r in ((0, r1), (8, r2)):
                    if r not in ("sp", "xzr"):
                        out.append((r, base_addr + k, base_addr + k + 8, "slot"))
                if is_ld:
                    regs.pop(r1, None)
                    regs.pop(r2, None)
                if post is not None:
                    regs[base] = ("sp", bv + post)
            elif re.fullmatch(r"(str|ldr) (\w+), \[(\w+)(?:, (-?\d+))?\]", s):
                m = re.fullmatch(r"(str|ldr) (\w+), \[(\w+)(?:, (-?\d+))?\]", s)
                is_ld = m.group(1) == "ldr"
                if is_ld != load:
                    raise Fail("unexpected %s in %s: %r" % (m.group(1), "epilogue" if load else "prologue", l))
                r, base = a64_reg64(m.group(2)), a64_reg64(m.group(3))
                if None in (r, base) or r == "sp":
                    raise Fail("unhandled arm64 %s: %r" % (m.group(1), l))
                bv = require_sp_val(base, l)
                addr = bv + int(m.group(4) or 0)
                if r not in ("sp", "xzr"):
                    out.append((r, addr, addr + 8, "slot"))
                if is_ld:
                    regs.pop(r, None)
            else:
                raise Fail("unhandled arm64 frame instruction: %r" % l)
        sp_state = regs.get(sp_reg)
        if not (isinstance(sp_state, tuple) and sp_state[0] == "sp"):
            raise Fail("SP became unknown after: %r" % l)

    end_sp = regs[sp_reg][1]
    fp_state = regs.get(fp_reg)
    end_fp = fp_state[1] if (isinstance(fp_state, tuple) and fp_state[0] == "sp") else None
    return out, end_sp, end_fp


def regs_used(arch, abi, body):
    callee = abi["gp"] | abi["fp"]
    used = set()
    for l in body:
        used |= (amd64_regs_in(l) if arch == "amd64" else a64_regs_in(l)) & callee
    return used


def check_probe(arch, pro, min_frame=8192):
    """Windows: enforce large frame floor (>= min_frame) and verify exact probe
    instruction order, loop labels, branch destinations and final-page touch."""
    if arch == "amd64":
        alloc = [int(l.split("$")[1].split(",")[0]) for l in pro if re.match(r"subq\s+\$\d+,\s*%rsp$", l)]
        total = sum(alloc)
        if total < min_frame:
            raise Fail("Windows fixture frame %d < %d: too small to verify stack probe" % (total, min_frame))
        first = next(k for k, l in enumerate(pro) if re.match(r"subq\s+\$\d+,\s*%rsp$", l))
        before = pro[:first]
        # Exact sequence before `subq $total, %rsp`:
        #   leaq -<total>(%rsp), %r10
        #   movq %rsp, %r11
        # <head>:
        #   subq $4096, %r11
        #   cmpq %r10, %r11
        #   jbe <done>
        #   orq $0, (%r11)
        #   jmp <head>
        # <done>:
        lea_idx = next((k for k, l in enumerate(before)
                        if re.fullmatch(r"leaq\s+-\d+\(%rsp\),\s*%r10", l)), None)
        if lea_idx is None:
            raise Fail("probe loop lacks leaq -%d(%%rsp), %%r10 before the allocation" % total)
        bound_val = int(re.search(r"-(\d+)\(", before[lea_idx]).group(1))
        if bound_val != total:
            raise Fail("probe bound %d does not match the %d-byte allocation" % (bound_val, total))
        seq = before[lea_idx:]
        if len(seq) < 9:
            raise Fail("incomplete amd64_win probe loop before allocation: %r" % seq)
        if not re.fullmatch(r"movq\s+%rsp,\s*%r11", seq[1]):
            raise Fail("probe loop step 1 expected `movq %%rsp, %%r11`, got %r" % seq[1])
        if not is_label(seq[2]):
            raise Fail("probe loop step 2 expected loop head label, got %r" % seq[2])
        head = seq[2][:-1]
        if not re.fullmatch(r"subq\s+\$4096,\s*%r11", seq[3]):
            raise Fail("probe loop step 3 expected `subq $4096, %%r11`, got %r" % seq[3])
        if not re.fullmatch(r"cmpq\s+%r10,\s*%r11", seq[4]):
            raise Fail("probe loop step 4 expected `cmpq %%r10, %%r11`, got %r" % seq[4])
        m_exit = re.fullmatch(r"jbe\s+(\S+)", seq[5])
        if not m_exit:
            raise Fail("probe loop step 5 expected `jbe <done>`, got %r" % seq[5])
        done = m_exit.group(1)
        if done == head:
            raise Fail("probe exit branch jumps to loop head %r" % head)
        if not re.fullmatch(r"orq\s+\$0,\s*\(%r11\)", seq[6]):
            raise Fail("probe loop step 6 expected `orq $0, (%%r11)`, got %r" % seq[6])
        m_back = re.fullmatch(r"jmp\s+(\S+)", seq[7])
        if not m_back or m_back.group(1) != head:
            raise Fail("probe back-edge must jump to loop head %r, got %r" % (head, seq[7]))
        if not is_label(seq[8]) or seq[8][:-1] != done:
            raise Fail("probe done label must be %r, got %r" % (done, seq[8]))
        # Final page touch immediately after `subq $total, %rsp` (within one guard page)
        if first + 1 >= len(pro) or not re.fullmatch(r"orq\s+\$0,\s*\(%rsp\)", pro[first + 1]):
            raise Fail("amd64_win prologue lacks `orq $0, (%%rsp)` immediately after `subq $%d, %%rsp`" % total)
        return total

    total = 0
    first = None
    for k, l in enumerate(pro):
        s = re.sub(r"\s+", " ", l.replace("#", "").replace("\t", " ")).strip()
        m = re.fullmatch(r"sub sp, sp, (\d+)(, lsl 12)?", s)
        if m:
            total += int(m.group(1)) << (12 if m.group(2) else 0)
            first = k if first is None else first
        m = re.fullmatch(r"stp x29, x30, \[sp, -(\d+)\]!", s)
        if m:
            total += int(m.group(1))
            first = k if first is None else first
    if total < min_frame:
        raise Fail("Windows fixture frame %d < %d: too small to verify stack probe" % (total, min_frame))
    before = [re.sub(r"\s+", " ", l.replace("#", "").replace("\t", " ")).strip() for l in pro[:first]]
    # Exact sequence before sp moves:
    #   mov x16, <lo>
    #   [movk x16, <hi>, lsl 16]
    #   sub x16, sp, x16
    #   mov x17, sp
    # <head>:
    #   sub x17, x17, 1, lsl 12
    #   cmp x17, x16
    #   b.ls <done>
    #   ldr xzr, [x17]
    #   b <head>
    # <done>:
    #   ldr xzr, [x16]
    mov_idx = next((k for k, l in enumerate(before) if re.fullmatch(r"mov x16, \d+", l)), None)
    if mov_idx is None:
        raise Fail("arm64_win probe loop lacks `mov x16, <size>` before sp moves")
    idx = mov_idx
    n = int(re.fullmatch(r"mov x16, (\d+)", before[idx]).group(1))
    idx += 1
    if idx < len(before):
        mk = re.fullmatch(r"movk x16, (\d+), lsl 16", before[idx])
        if mk:
            n |= int(mk.group(1)) << 16
            idx += 1
    if n != total:
        raise Fail("probe bound %d does not match the %d-byte allocation" % (n, total))
    seq = before[idx:]
    if len(seq) < 10:
        raise Fail("incomplete arm64_win probe loop before sp moves: %r" % seq)
    if seq[0] != "sub x16, sp, x16":
        raise Fail("probe step 0 expected `sub x16, sp, x16`, got %r" % seq[0])
    if seq[1] != "mov x17, sp":
        raise Fail("probe step 1 expected `mov x17, sp`, got %r" % seq[1])
    if not is_label(seq[2]):
        raise Fail("probe step 2 expected loop head label, got %r" % seq[2])
    head = seq[2][:-1]
    if seq[3] != "sub x17, x17, 1, lsl 12":
        raise Fail("probe step 3 expected `sub x17, x17, 1, lsl 12`, got %r" % seq[3])
    if seq[4] != "cmp x17, x16":
        raise Fail("probe step 4 expected `cmp x17, x16`, got %r" % seq[4])
    m_exit = re.fullmatch(r"b\.ls (\S+)", seq[5])
    if not m_exit:
        raise Fail("probe step 5 expected `b.ls <done>`, got %r" % seq[5])
    done = m_exit.group(1)
    if done == head:
        raise Fail("probe exit branch jumps to loop head %r" % head)
    if seq[6] != "ldr xzr, [x17]":
        raise Fail("probe step 6 expected `ldr xzr, [x17]`, got %r" % seq[6])
    m_back = re.fullmatch(r"b (\S+)", seq[7])
    if not m_back or m_back.group(1) != head:
        raise Fail("probe back-edge must jump to loop head %r, got %r" % (head, seq[7]))
    if not is_label(seq[8]) or seq[8][:-1] != done:
        raise Fail("probe done label must be %r, got %r" % (done, seq[8]))
    if seq[9] != "ldr xzr, [x16]":
        raise Fail("probe step 9 expected final-page touch `ldr xzr, [x16]` after done label, got %r" % seq[9])
    return total


def check_text(target, text):
    abi = ABI[target]
    arch = abi["arch"]
    lines = fn_lines(text)
    pro, epis, body = split_frame(arch, lines)
    if not epis:
        raise Fail("no epilogue (ret) found")
    sv, pro_sp, pro_fp = saves(arch, abi, pro, False, init_sp=0, init_fp=None)
    saved = [r for r, _, _, _ in sv]
    if len(set(saved)) != len(saved):
        raise Fail("a register is saved twice: %s" % saved)
    # Every saved register (including fp/lr/rbp and pushq slots) must occupy a
    # disjoint byte range relative to entry SP = 0
    ranges = sorted((lo, hi, r) for r, lo, hi, _ in sv)
    for (o0, e0, r0), (o1, e1, r1) in zip(ranges, ranges[1:]):
        if e0 > o1:
            raise Fail("overlapping saved stack slots (entry-SP relative): %s [%d, %d) and %s [%d, %d)"
                       % (r0, o0, e0, r1, o1, e1))
    callee = abi["gp"] | abi["fp"]
    used = regs_used(arch, abi, body)
    miss = used - set(saved)
    if miss:
        raise Fail("callee-saved registers used but not saved: %s" % sorted(miss))
    cell = {r: (lo, hi) for r, lo, hi, _ in sv}
    pushes = [r for r, _, _, k in sv if k == "push"]
    for e in epis:
        rs, epi_sp, _ = saves(arch, abi, e, True, init_sp=pro_sp, init_fp=pro_fp)
        if epi_sp != 0:
            raise Fail("epilogue leaves stack unbalanced (entry-SP offset %d != 0):\n  %s"
                       % (epi_sp, "\n  ".join(e)))
        if sorted(r for r, _, _, _ in rs) != sorted(saved):
            raise Fail("epilogue restores %s, the prologue saved %s:\n  %s"
                       % (sorted(r for r, _, _, _ in rs), sorted(saved), "\n  ".join(e)))
        if arch == "amd64":
            pops = [r for r, _, _, k in rs if k == "push"]
            if pops != pushes[::-1]:
                raise Fail("pops %s are not the pushes %s reversed" % (pops, pushes))
        for r, lo, hi, _ in rs:
            if cell[r] != (lo, hi):
                raise Fail("%s restored from [%d, %d), saved to [%d, %d)"
                           % (r, lo, hi, cell[r][0], cell[r][1]))
    total = check_probe(arch, pro) if abi["win"] else None
    ngp = len(used & abi["gp"])
    nfp = len(used & abi["fp"])
    if ngp < 5 or (abi["fp"] and nfp < 3):
        raise Fail("fixture too weak: body uses %d integer / %d fp callee-saved registers" % (ngp, nfp))
    nsaved_callee = len(set(saved) & callee)
    return pro, epis, dict(saved=nsaved_callee, gp=ngp, fp=nfp, frame=total, epilogues=len(epis))


# ---------------------------------------------------------------- objects

def obj_fn_bytes(data):
    if data[:4] == b"\x7fELF":
        shoff, = struct.unpack_from("<Q", data, 0x28)
        shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 0x3A)
        secs = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + k * shentsize) for k in range(shnum)]
        for s in secs:
            if s[1] == 2:  # SHT_SYMTAB
                strtab = secs[s[6]]
                for k in range(s[5] // 24):
                    nm, info, other, shndx, value, size = struct.unpack_from("<IBBHQQ", data, s[4] + k * 24)
                    name = data[strtab[4] + nm:data.index(b"\0", strtab[4] + nm)].decode()
                    if name == FN:
                        sec = secs[shndx]
                        end = value + size if size else sec[5]
                        return data[sec[4] + value:sec[4] + end]
        raise Fail("symbol %s not found in the ELF object" % FN)
    machine, nsec, _, symptr, nsym, optsz, _ = struct.unpack_from("<HHIIIHH", data, 0)
    if machine not in (0x8664, 0xAA64):
        raise Fail("not an ELF64 or COFF object (machine %#x)" % machine)
    secs = [struct.unpack_from("<8sIIIIIIHHI", data, 20 + optsz + 40 * k) for k in range(nsec)]
    strtab = symptr + 18 * nsym
    k = 0
    syms = []
    while k < nsym:
        raw, value, secnum, typ, cls, naux = struct.unpack_from("<8sIhHBB", data, symptr + 18 * k)
        if raw[:4] == b"\0\0\0\0":
            off, = struct.unpack_from("<I", raw, 4)
            name = data[strtab + off:data.index(b"\0", strtab + off)].decode()
        else:
            name = raw.rstrip(b"\0").decode()
        syms.append((name, value, secnum))
        k += 1 + naux
    for name, value, secnum in syms:
        if name == FN and secnum > 0:
            sec = secs[secnum - 1]
            nxt = min([v for n, v, s in syms if s == secnum and v > value] + [sec[3]])
            return data[sec[4] + value:sec[4] + nxt]
    raise Fail("symbol %s not found in the COFF object" % FN)


def amd64_compile_steps(lines):
    steps = []
    for l in lines:
        if is_label(l):
            steps.append(("label", l[:-1]))
            continue
        parts = l.split()
        op = parts[0]
        if op in ("jbe", "jmp") and len(parts) == 2:
            steps.append(("branch", op, parts[1]))
            continue
        e = amd64_encode(l)
        if e is None:
            raise Fail("cannot encode frame instruction %r" % l)
        steps.append(("ins", re.compile(e.encode("latin1"), re.S)))
    return steps


def amd64_match_at(steps, code, start):
    pos = start
    labels = {}
    branches = []
    n = len(code)
    for st in steps:
        kind = st[0]
        if kind == "label":
            labels[st[1]] = pos
        elif kind == "ins":
            m = st[1].match(code, pos)
            if not m:
                return False
            pos = m.end()
        else:
            _, op, target = st
            if op == "jbe":
                if pos + 2 <= n and code[pos] == 0x76:
                    disp, = struct.unpack_from("<b", code, pos + 1)
                    pos += 2
                elif pos + 6 <= n and code[pos:pos + 2] == b"\x0f\x86":
                    disp, = struct.unpack_from("<i", code, pos + 2)
                    pos += 6
                else:
                    return False
            else:  # jmp
                if pos + 2 <= n and code[pos] == 0xeb:
                    disp, = struct.unpack_from("<b", code, pos + 1)
                    pos += 2
                elif pos + 5 <= n and code[pos] == 0xe9:
                    disp, = struct.unpack_from("<i", code, pos + 1)
                    pos += 5
                else:
                    return False
            branches.append((target, pos, disp))
    for target, next_ip, disp in branches:
        if target not in labels or next_ip + disp != labels[target]:
            return False
    return True


def a64_pattern(lines):
    label_pos = {}
    idx = 0
    for l in lines:
        if is_label(l):
            label_pos[l[:-1]] = idx
        else:
            idx += 1
    out = []
    idx = 0
    for l in lines:
        if is_label(l):
            continue
        parts = l.split()
        op = parts[0]
        if op in ("b.ls", "b") and len(parts) == 2:
            target = parts[1]
            if target not in label_pos:
                raise Fail("arm64 branch target %r not found in frame" % target)
            out += a64_branch_exact(op, label_pos[target] - idx)
            idx += 1
            continue
        e = a64_encode(l)
        if e is None:
            raise Fail("cannot encode frame instruction %r" % l)
        out += e
        idx += len(e)
    return out


def a64_match(words, pat, at):
    if at + len(pat) > len(words):
        return False
    return all((words[at + k] & m) == (v & m) for k, (v, m) in enumerate(pat))


def check_obj(target, pro, epis, code):
    arch = ABI[target]["arch"]
    if arch == "amd64":
        if not amd64_match_at(amd64_compile_steps(pro), code, 0):
            raise Fail("object prologue differs from the text prologue:\n  %s\n  object: %s"
                       % ("\n  ".join(pro), code[:64].hex()))
        for e in epis:
            steps = amd64_compile_steps(e)
            if not any(amd64_match_at(steps, code, k) for k in range(len(code))):
                raise Fail("text epilogue not in the object:\n  %s" % "\n  ".join(e))
        return
    words = list(struct.unpack_from("<%dI" % (len(code) // 4), code))
    if not a64_match(words, a64_pattern(pro), 0):
        raise Fail("object prologue differs from the text prologue:\n  %s\n  object: %s"
                   % ("\n  ".join(pro), " ".join("%08x" % w for w in words[:24])))
    for e in epis:
        p = a64_pattern(e)
        if not any(a64_match(words, p, k) for k in range(len(words))):
            raise Fail("text epilogue not in the object:\n  %s" % "\n  ".join(e))


def compile_both(qbe, ssa, target):
    with tempfile.TemporaryDirectory() as d:
        text = os.path.join(d, "f.s")
        obj = os.path.join(d, "f.o")
        subprocess.run([qbe, "-t", target, "-o", text, ssa], check=True)
        subprocess.run([qbe, "-t", target, "--obj", "-o", obj, ssa], check=True)
        return open(text).read(), open(obj, "rb").read()


def check_both(target, text, obj):
    pro, epis, info = check_text(target, text)
    check_obj(target, pro, epis, obj_fn_bytes(obj))
    return info


def mutants(target, text, obj):
    """(name, text, obj) variants of a passing pair that must be rejected"""
    abi = ABI[target]
    arch = abi["arch"]
    lines = text.split("\n")
    body = fn_lines(text)
    pro, epis, _ = split_frame(arch, body)
    out = []

    def drop(name, pred, where):
        for k, l in enumerate(lines):
            if l.strip() in where and pred(l.strip()):
                out.append((name, "\n".join(lines[:k] + lines[k + 1:]), obj))
                return
        raise Fail("self-test: no line to drop for %s" % name)

    def edit(name, pred, where, f):
        for k, l in enumerate(lines):
            if l.strip() in where and pred(l.strip()):
                out.append((name, "\n".join(lines[:k] + [f(l)] + lines[k + 1:]), obj))
                return
        raise Fail("self-test: no line to edit for %s" % name)

    callee = abi["gp"] | abi["fp"]
    sv_all, pro_sp, pro_fp = saves(arch, abi, pro, False, init_sp=0, init_fp=None)
    def is_save(l, load=False):
        try:
            s_list, _, _ = saves(arch, abi, [l], load, init_sp=0, init_fp=0)
        except Fail:
            return False
        return any(r in callee for r, _, _, _ in s_list)
    drop("missing save", lambda l: is_save(l), pro)
    drop("missing restore", lambda l: is_save(l, True), epis[-1])
    code = obj_fn_bytes(obj)
    at = obj.index(code)
    frame_set = set(pro) | {l for e in epis for l in e}

    def patch_amd64_xmm_slot(name, reg, old_off, new_off, base="rsp"):
        ov_lines = lines[:]
        ov_obj = bytearray(obj)
        patched_txt = 0
        for k, l in enumerate(ov_lines):
            st = l.strip()
            if st in frame_set and st.startswith("movups") and ("%" + reg) in st and ("%d(%%%s)" % (old_off, base)) in st:
                new_st = st.replace("%d(%%%s)" % (old_off, base), "%d(%%%s)" % (new_off, base))
                ov_lines[k] = l.replace(st, new_st)
                old_rx = re.compile(amd64_encode(st).encode("latin1"), re.S)
                m_old = old_rx.search(bytes(ov_obj), at, at + len(code))
                if not m_old:
                    raise Fail("self-test: could not locate %r in object for %s" % (st, name))
                old_bytes = bytes(ov_obj[m_old.start():m_old.end()])
                if old_off <= 127 and new_off <= 127:
                    new_bytes = old_bytes[:-1] + struct.pack("<b", new_off)
                elif old_off > 127 and new_off > 127:
                    new_bytes = old_bytes[:-4] + struct.pack("<i", new_off)
                else:
                    raise Fail("self-test: disp width mismatch (%d -> %d) for %s" % (old_off, new_off, name))
                ov_obj[m_old.start():m_old.end()] = new_bytes
                patched_txt += 1
        if patched_txt < 2:
            raise Fail("self-test: could not build %s mutant for %s" % (name, target))
        out.append((name, "\n".join(ov_lines), bytes(ov_obj)))

    def patch_a64_slot(name, reg, old_off, new_off):
        ov_lines = lines[:]
        ov_obj = bytearray(obj)
        patched = 0
        for k, l in enumerate(ov_lines):
            st = l.strip()
            if st in frame_set and re.search(r"\b%s\b" % reg, st) and re.search(r"#?%d\]" % old_off, st):
                new_st = re.sub(r"(#?)%d\]" % old_off, lambda m: "%s%d]" % (m.group(1), new_off), st)
                ov_lines[k] = l.replace(st, new_st)
                old_w = struct.pack("<I", a64_encode(st)[0][0])
                new_w = struct.pack("<I", a64_encode(new_st)[0][0])
                pos = bytes(ov_obj).find(old_w, at, at + len(code))
                if pos < 0:
                    raise Fail("self-test: could not locate %r word in object for %s" % (st, name))
                ov_obj[pos:pos + 4] = new_w
                patched += 1
        if patched < 2:
            raise Fail("self-test: could not build %s mutant for %s" % (name, target))
        out.append((name, "\n".join(ov_lines), bytes(ov_obj)))

    if arch == "amd64":
        pops = [l for l in epis[-1] if l.startswith("popq")]
        if len(pops) >= 2:
            k0 = lines.index("\t" + pops[0])
            k1 = lines.index("\t" + pops[1])
            sw = lines[:]
            sw[k0], sw[k1] = sw[k1], sw[k0]
            out.append(("pops out of order", "\n".join(sw), obj))
        if abi["fp"]:
            edit("restore from another cell", lambda l: l.startswith("movups") and l.endswith("%xmm6"),
                 epis[-1], lambda l: re.sub(r"(\d+)\(", lambda m: "%d(" % (int(m.group(1)) + 16), l, count=1))
            # 1) Retarget one xmm save+restore onto the previous xmm's slot (text + object)
            sv_xmm = [(r, lo - pro_sp) for r, lo, _, k in sv_all if k == "slot"]
            pair = next(((sv_xmm[i], sv_xmm[i + 1]) for i in range(len(sv_xmm) - 1)
                         if (sv_xmm[i][1] <= 127) == (sv_xmm[i + 1][1] <= 127)), None)
            if pair is None:
                raise Fail("self-test: no same-width xmm slot pair for overlap mutant on %s" % target)
            patch_amd64_xmm_slot("overlapping save slots", pair[1][0], pair[1][1], pair[0][1])
            # 2) Retarget xmm6 save+restore onto the pushq GPR slots (text + object)
            push_los = sorted(lo for _, lo, _, k in sv_all if k == "push")
            xmm6_off = next((lo - pro_sp for r, lo, _, k in sv_all if r == "xmm6" and k == "slot"), None)
            if not push_los or xmm6_off is None:
                raise Fail("self-test: missing pushq or xmm6 slot for pushq-overlap mutant on %s" % target)
            patch_amd64_xmm_slot("save overlaps pushq slot", "xmm6", xmm6_off, push_los[0] - pro_sp)
    else:
        edit("restore from another cell", lambda l: is_save(l, True), epis[-1],
             lambda l: re.sub(r"(\d+)\]", lambda m: "%d]" % (int(m.group(1)) + 8), l, count=1))
        # Narrowing d8/d9 save and restore to s8/s9 in text (object unchanged) must fail
        narrow_lines = lines[:]
        changed = 0
        for k, l in enumerate(narrow_lines):
            if l.strip() in frame_set and re.search(r"\bd[89]\b", l):
                narrow_lines[k] = re.sub(r"\bd([89])\b", r"s\1", l)
                changed += 1
        if changed < 2:
            raise Fail("self-test: could not build 32-bit fp save/restore mutant for %s" % target)
        out.append(("32-bit fp save/restore", "\n".join(narrow_lines), obj))
        # 1) Retarget d10/d11 save+restore onto d8/d9's slot (text + object)
        sv_map = {r: lo for r, lo, _, _ in sv_all}
        if "d8" in sv_map and "d10" in sv_map and "x29" in sv_map:
            patch_a64_slot("overlapping save slots", "d10", sv_map["d10"] - pro_sp, sv_map["d8"] - pro_sp)
            # 2) Retarget d8/d9 save+restore onto x29/x30's slot (text + object)
            patch_a64_slot("save overlaps fp/lr", "d8", sv_map["d8"] - pro_sp, sv_map["x29"] - pro_sp)
        else:
            raise Fail("self-test: expected d8, d10 and x29 saved for %s" % target)
    if abi["win"]:
        if arch == "amd64":
            drop("missing page probe", lambda l: l.startswith("orq") and "(%r11)" in l, pro)
            drop("missing final page probe", lambda l: l.startswith("orq") and "(%rsp)" in l, pro)
            edit("probe bound short of the frame", lambda l: l.startswith("leaq") and "%r10" in l, pro,
                 lambda l: re.sub(r"-(\d+)\(", lambda m: "-%d(" % (int(m.group(1)) - 4096), l))
            done_lbl = next(l.split()[1] for l in pro if l.startswith("jbe "))
            edit("probe back-edge jumps to done", lambda l: l.startswith("jmp "), pro,
                 lambda l: re.sub(r"(jmp\s+)\S+", r"\1" + done_lbl, l))
            # Patch only the object's probe back-edge `eb <neg_disp>` -> `eb 00` (jump to next insn)
            jmp_off = next((k for k in range(len(code) - 1)
                            if code[k] == 0xeb and code[k + 1] >= 0x80), None)
            if jmp_off is None:
                raise Fail("self-test: no amd64 probe back-edge byte found in object")
            p = at + jmp_off + 1
            out.append(("object probe back-edge patched", text, obj[:p] + b"\x00" + obj[p + 1:]))
        else:
            drop("missing page probe", lambda l: l.replace("\t", " ").startswith("ldr xzr, [x17]"), pro)
            edit("probe bound short of the frame", lambda l: l.replace("\t", " ").startswith("mov x16"), pro,
                 lambda l: re.sub(r"(\d+)$", lambda m: str(int(m.group(1)) - 4096), l))
            done_lbl = next(l.split()[1] for l in pro if l.startswith("b.ls"))
            edit("probe back-edge jumps to done", lambda l: l.split()[0] == "b", pro,
                 lambda l: re.sub(r"(b\s+)\S+", r"\1" + done_lbl, l))
            # Patch only the object's probe back-edge `b -4` (0x17fffffc) -> `b +1` (0x14000001)
            back_bytes = struct.pack("<I", 0x17fffffc)
            b_off = code.find(back_bytes)
            if b_off < 0:
                raise Fail("self-test: no arm64 probe back-edge word found in object")
            p = at + b_off
            out.append(("object probe back-edge patched", text,
                        obj[:p] + struct.pack("<I", 0x14000001) + obj[p + 4:]))
            # Indirect SP modification before ret (text + COFF object in sync):
            # shift the epilogue left inside the function bytes and insert extra insns before ret.
            def build_a64_epi_extra(extra_insns):
                ret_idx = max(k for k, l in enumerate(lines) if l.strip() == "ret")
                new_lines = lines[:ret_idx] + ["\t" + ins for ins in extra_insns] + lines[ret_idx:]
                orig_epi_words = [w for w, _ in a64_pattern(epis[-1])]
                orig_epi_bytes = b"".join(struct.pack("<I", w) for w in orig_epi_words)
                epi_pos = code.rfind(orig_epi_bytes)
                if epi_pos < len(extra_insns) * 4:
                    raise Fail("self-test: cannot locate arm64_win epilogue in object")
                extra_bytes = b"".join(struct.pack("<I", a64_encode(ins)[0][0]) for ins in extra_insns)
                new_epi_bytes = orig_epi_bytes[:-4] + extra_bytes + orig_epi_bytes[-4:]
                start_off = at + epi_pos - len(extra_bytes)
                end_off = at + epi_pos + len(orig_epi_bytes)
                new_obj = obj[:start_off] + new_epi_bytes + obj[end_off:]
                return "\n".join(new_lines), new_obj

            pos_t, pos_o = build_a64_epi_extra(["mov x17, sp", "add sp, x17, #0"])
            check_both(target, pos_t, pos_o)  # positive control: balanced indirect SP copy must pass
            neg1_t, neg1_o = build_a64_epi_extra(["mov x17, sp", "add sp, x17, #16"])
            out.append(("indirect SP unbalanced (+16)", neg1_t, neg1_o))
            neg2_t, neg2_o = build_a64_epi_extra(["add sp, x17, #0"])
            out.append(("SP from unknown register", neg2_t, neg2_o))
            # movk overwrites its 16-bit halfword rather than OR-ing into the previous value
            movk_pos_t, movk_pos_o = build_a64_epi_extra(
                ["mov x16, #0", "movk x16, #1, lsl #16", "movk x16, #0, lsl #16", "add sp, sp, x16"])
            check_both(target, movk_pos_t, movk_pos_o)
            movk_neg_t, movk_neg_o = build_a64_epi_extra(
                ["mov x16, #0", "movk x16, #1, lsl #16", "movk x16, #0, lsl #16",
                 "add sp, sp, x16", "sub sp, sp, #16, lsl #12"])
            out.append(("movk overwrite unbalanced (-65536)", movk_neg_t, movk_neg_o))
    mid = at + (8 if arch == "amd64" else 16)
    bad = obj[:mid] + bytes([obj[mid] ^ 0x5A]) + obj[mid + 1:]
    out.append(("object prologue byte changed", text, bad))
    k = obj.index(code) + len(code) - (2 if arch == "amd64" else 8)
    bad = obj[:k] + bytes([obj[k] ^ 0x5A]) + obj[k + 1:]
    out.append(("object epilogue byte changed", text, bad))
    return out


def main(argv):
    self_test = "--self-test" in argv
    if self_test:
        argv.remove("--self-test")
    if len(argv) < 4:
        print(__doc__, file=sys.stderr)
        return 2
    qbe, ssa, targets = argv[1], argv[2], argv[3:]
    rc = 0
    for t in targets:
        try:
            text, obj = compile_both(qbe, ssa, t)
            info = check_both(t, text, obj)
            print("[PASS] K1(b) %s: text + --obj frames: %d callee-saved saved (%d int / %d fp used), %d epilogue(s)%s"
                  % (t, info["saved"], info["gp"], info["fp"], info["epilogues"],
                     ", %d-byte frame probed" % info["frame"] if info["frame"] else ""))
            if self_test:
                ms = mutants(t, text, obj)
                for name, mt, mo in ms:
                    try:
                        check_both(t, mt, mo)
                    except Fail as err:
                        if "overlap" in name and "overlapping" not in str(err):
                            raise Fail("self-test: mutant '%s' failed for wrong reason: %s" % (name, err))
                        if name in ("indirect SP unbalanced (+16)", "movk overwrite unbalanced (-65536)") and "unbalanced" not in str(err):
                            raise Fail("self-test: mutant '%s' failed for wrong reason: %s" % (name, err))
                        if name == "SP from unknown register" and "SP became unknown" not in str(err):
                            raise Fail("self-test: mutant '%s' failed for wrong reason: %s" % (name, err))
                        continue
                    raise Fail("self-test: mutant '%s' was accepted" % name)
                print("[PASS] K1(b) %s self-test: %d mutants rejected (%s)"
                      % (t, len(ms), ", ".join(n for n, _, _ in ms)))
        except Fail as e:
            print("FAIL: K1(b) %s: %s" % (t, e), file=sys.stderr)
            rc = 1
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv))
