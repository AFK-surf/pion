#!/usr/bin/env python3
"""P124: structural checks for QBE `arm64_win` output.

  asm <file.s> [--seh]       every function of the text: no x18 / w18 at all
                             (the TEB register), no ELF directives, no BTI hint;
                             prologue / epilogue shape (allocation, x29/x30,
                             callee saves, `mov x29, sp`), 4 KB page probes
                             before any allocation of 4 KB or more, epilogues
                             that undo exactly what the prologue did, and
                             every x19-x28 / d8-d15 the body writes saved.
                             With --seh each prologue / epilogue instruction
                             carries exactly the one `.seh_*` directive that
                             describes it.
  obj <file.obj> <file.s>    ARM64 COFF (machine 0xAA64) built from the --seh
                             text: every function has a .pdata entry whose
                             .xdata unwind codes (decoded here: the Windows
                             ARM64 encoding, save_next included) replay to the
                             same saves / allocation as the prologue, the
                             function length matches, and every epilogue
                             scope starts at an epilogue whose codes undo it.
  pe <file.exe> [--stack N]  PE32+ for ARM64 (0xAA64), console subsystem,
                             optional SizeOfStackReserve check.
Exit status 1 with a FAIL line on the first violation.
"""
import re
import struct
import sys

CS_X = {"x%d" % n for n in range(19, 29)}
CS_D = {"d%d" % n for n in range(8, 16)}


def fail(msg):
    print("FAIL: p124 " + msg, file=sys.stderr)
    sys.exit(1)


def imm(s):
    s = s.strip().lstrip("#")
    return int(s, 0)


# ---------------------------------------------------------------- asm --

VOLATILE_DST = re.compile(r"^\S+\s+(?:[wx](?:[0-9]|1[0-8]|zr)|[sdqvb][0-7])\s*(?:,|$)")
SECTION = re.compile(r"^\s*\.(section|text|data|bss)\b")
TEXT_SECTION = re.compile(r"^\s*(\.text\b|\.section\s+\.text)")
END_FUNCTION = re.compile(r"^/\* end function (\S+) \*/")
FUNCTION_LABEL = re.compile(r'^([A-Za-z_.$][\w.$]*):$')
LABEL = re.compile(r"^\s*[\w.$]+:\s*$")
MEMORY = re.compile(r"^\[(\w+)(?:,\s*#?(-?\w+))?\](!?)$")
TEB = re.compile(r"\b[xw]18\b")
SET_FP = re.compile(r"^\s*mov\s+x29,\s*sp\s*$")
SET_FP_PREFIX = re.compile(r"^\s*mov\s+x29,\s*sp")
X_REG = re.compile(r"^x\d+$")
GP_REG = re.compile(r"^[wx](\d+)$")
FP_REG = re.compile(r"^[sdqvb](\d+)")
ELF = re.compile(r"(?m)^\s*\.(type|size)\b|\.note\.GNU-stack|@progbits|@function")
DATA_ASCII = re.compile(r'(?m)^\s*\.asci[iz]\s+"(?:\\.|[^"\\])*"\s*$')
PROBE = re.compile(r"ldr\s+xzr,\s*\[x17\]")
LONG = re.compile(r"^\s*\.long\b")
COFF_SECTION = re.compile(r'^\.section\s+\.(text|data|bss|rdata)(?:\$(\S+?))?,"(\w+)"(?:,one_only,(\S+))?$')


def functions(text):
    """[(name, [lines])] of each function body (label .. end marker)."""
    out = []
    cur = None
    name = None
    in_text = False
    for ln in text.split("\n"):
        if "." in ln and SECTION.match(ln):
            in_text = TEXT_SECTION.match(ln) is not None
        m = ln.startswith("/*") and END_FUNCTION.match(ln)
        if m:
            if cur is None or m.group(1) != name:
                fail("unbalanced end marker for %s" % m.group(1))
            out.append((name, cur))
            cur = None
            continue
        if cur is not None:
            cur.append(ln)
            continue
        m = in_text and ln.endswith(":") and FUNCTION_LABEL.match(ln)
        if m and not m.group(1).startswith(".L"):
            name = m.group(1)
            cur = []
    return out


def is_dir(ln):
    return ln.strip().startswith(".")


def is_label(ln):
    return ":" in ln and LABEL.match(ln) is not None


def split_insn(ln):
    s = ln.strip()
    if not s or s.startswith("/*") or is_dir(s) or is_label(s):
        return None
    parts = s.split(None, 1)
    ops = []
    if len(parts) > 1:
        if "[" not in parts[1] and "]" not in parts[1]:
            return parts[0], [o.strip() for o in parts[1].split(",")]
        depth = 0
        cur = ""
        for ch in parts[1]:
            if ch == "[":
                depth += 1
            if ch == "]":
                depth -= 1
            if ch == "," and depth == 0:
                ops.append(cur.strip())
                cur = ""
            else:
                cur += ch
        ops.append(cur.strip())
    return parts[0], ops


def mem(op):
    """'[sp, #16]' / '[sp, #-48]!' -> (base, off, preindex)"""
    m = MEMORY.match(op)
    if not m:
        return None
    return m.group(1), int(m.group(2), 0) if m.group(2) else 0, m.group(3) == "!"


class Frame:
    """Entry-sp-relative effect of a prologue: saves {reg: offset}, total."""

    def __init__(self):
        self.saves = {}
        self.total = 0
        self.ninsn = 0
        self.kinds = []


def seh_for(op, ops, x16):
    """The .seh directive (normalized) that must describe an instruction,
    and the frame effect as (alloc, [(reg, sp_off)], fplr_x)."""
    a = ", ".join(ops)
    if op == "sub" and ops[0] == "sp" and ops[1] == "sp":
        if ops[2] == "x16":
            return ".seh_stackalloc %d" % x16, ("alloc", x16)
        n = imm(ops[2])
        if len(ops) > 3:
            if ops[3].replace(" ", "") != "lsl#12":
                fail("odd sp allocation: " + a)
            n <<= 12
        return ".seh_stackalloc %d" % n, ("alloc", n)
    if op == "add" and ops[0] == "sp" and ops[1] == "sp":
        if ops[2] == "x16":
            return ".seh_stackalloc %d" % x16, ("alloc", x16)
        n = imm(ops[2])
        if len(ops) > 3:
            n <<= 12
        return ".seh_stackalloc %d" % n, ("alloc", n)
    if op in ("stp", "ldp") and ops[0] == "x29" and ops[1] == "x30":
        if op == "stp":
            m = mem(ops[2])
            if not m or m[0] != "sp" or not m[2] or m[1] >= 0:
                fail("x29/x30 not saved with stp ..., [sp, #-N]!: " + a)
            return ".seh_save_fplr_x %d" % -m[1], ("fplr_x", -m[1])
        if ops[2] != "[sp]" or len(ops) != 4:
            fail("x29/x30 not restored with ldp ..., [sp], #N: " + a)
        return ".seh_save_fplr_x %d" % imm(ops[3]), ("fplr_x", imm(ops[3]))
    if op in ("stp", "ldp", "str", "ldr") and ops[0] in CS_X | CS_D:
        m = mem(ops[-1])
        if not m or m[0] != "sp" or m[2]:
            fail("callee save not at [sp, #off]: %s %s" % (op, a))
        r0 = ops[0]
        fp = r0[0] == "d"
        if op in ("stp", "ldp"):
            r1 = ops[1]
            if r1[0] != r0[0] or int(r1[1:]) != int(r0[1:]) + 1:
                fail("callee-save pair not consecutive: %s %s" % (op, a))
            kind = ".seh_save_fregp" if fp else ".seh_save_regp"
            return "%s %s, %d" % (kind, r0, m[1]), ("save", [(r0, m[1]), (r1, m[1] + 8)])
        kind = ".seh_save_freg" if fp else ".seh_save_reg"
        return "%s %s, %d" % (kind, r0, m[1]), ("save", [(r0, m[1])])
    if (op == "mov" and ops == ["x29", "sp"]) or (op == "mov" and ops == ["sp", "x29"]):
        return ".seh_set_fp", ("setfp", 0)
    return ".seh_nop", ("nop", 0)


def is_frame_insn(op, ops):
    """An instruction of the (non --seh) epilogue sequence."""
    if op in ("add", "sub") and ops[:2] == ["sp", "sp"]:
        return True
    if op in ("mov", "movk") and ops[0] == "x16":
        return True
    if op == "mov" and ops == ["sp", "x29"]:
        return True
    if op in ("ldp", "ldr", "stp", "str") and ops[0] in CS_X | CS_D | {"x29"}:
        m = mem(ops[2] if op in ("ldp", "stp") else ops[1])
        return (m is not None and m[0] == "sp") or ops[-2:] and ops[-2] == "[sp]"
    return False


def norm_dir(d):
    return " ".join(d.split())


def check_seq(name, lines, seh, epi):
    """Walk a prologue (epi False) or epilogue (epi True): returns
    (Frame, number of instructions)."""
    fr = Frame()
    x16 = None
    sp = 0  # prologue: entry-relative sp
    pending = []  # epilogue: effects in program order
    i = 0
    while i < len(lines):
        ln = lines[i]
        i += 1
        if is_label(ln) or not ln.strip():
            continue
        p = split_insn(ln)
        if p is None:
            fail("%s: unexpected directive in %s: %s" % (name, "epilogue" if epi else "prologue", ln.strip()))
        op, ops = p
        fr.ninsn += 1
        if op == "mov" and ops[0] == "x16":
            x16 = imm(ops[1])
        elif op == "movk" and ops[0] == "x16":
            sh = int(ops[2].split("#")[1]) if len(ops) > 2 else 0
            x16 = (x16 or 0) | (imm(ops[1]) << sh)
        want, eff = seh_for(op, ops, x16 if x16 is not None else -1)
        fr.kinds.append(eff[0])
        if eff[0] == "nop":
            # probe / large-constant helpers may only touch x16, x17, xzr
            dst = ops[0] if ops else ""
            if op not in ("b", "b.ls", "cmp") and dst not in ("x16", "x17", "xzr"):
                fail("%s: undescribed instruction in %s: %s" % (name, "epilogue" if epi else "prologue", ln.strip()))
        if seh:
            if i >= len(lines) or norm_dir(lines[i]) != norm_dir(want):
                got = lines[i].strip() if i < len(lines) else "<eof>"
                fail("%s: `%s` must be followed by `%s`, got `%s`" % (name, ln.strip(), want, got))
            i += 1
        if not epi:
            if eff[0] == "alloc":
                sp -= eff[1]
            elif eff[0] == "fplr_x":
                sp -= eff[1]
                fr.saves["x29"] = sp
                fr.saves["x30"] = sp + 8
            elif eff[0] == "save":
                for r, o in eff[1]:
                    if r in fr.saves:
                        fail("%s: %s saved twice" % (name, r))
                    fr.saves[r] = sp + o
        else:
            pending.append(eff)
    if not epi:
        fr.total = -sp
        return fr
    # epilogue: rebuild relative to the frame (sp at epilogue start = -total)
    return pending, fr.kinds


def check_function(name, lines, seh, want_probe_min=4096):
    body = []
    for l in lines:
        s = l.strip()
        if not s or s.startswith("/*"):
            continue
        body.append(s)
        if "18" in s and TEB.search(s):
            fail("%s: x18/w18 is the Windows TEB register: %s" % (name, s))
        if s.startswith((".type", ".size", "hint", ".hidden", ".note")):
            fail("%s: ELF / BTI line on arm64_win: %s" % (name, s))
    # prologue
    k = 0
    if seh:
        if norm_dir(body[0]) != ".seh_proc " + name:
            fail("%s: first line must be .seh_proc %s, got %s" % (name, name, body[0].strip()))
        if norm_dir(body[-1]) != ".seh_endproc":
            fail("%s: last line must be .seh_endproc" % name)
        if sum(1 for l in body if l.startswith(".seh_proc")) != 1:
            fail("%s: more than one .seh_proc" % name)
        k = 1
        end = next(j for j, l in enumerate(body) if l == ".seh_endprologue")
        pro = body[k:end]
        rest = body[end + 1:]
    else:
        end = next(j for j, l in enumerate(body) if SET_FP.match(l))
        pro = body[:end + 1]
        rest = body[end + 1:]
    fr = check_seq(name, pro, seh, False)
    if not SET_FP_PREFIX.match([l for l in pro if split_insn(l)][-1]):
        fail("%s: prologue must end with mov x29, sp" % name)
    if fr.total % 16:
        fail("%s: frame %d not 16-byte aligned" % (name, fr.total))
    if fr.saves.get("x29") is None or fr.saves.get("x30") != fr.saves["x29"] + 8:
        fail("%s: x29/x30 not saved" % name)
    # frame of 4 KB or more: probes touch each page before any allocation
    insns = [p for p in (split_insn(l) for l in pro) if p]

    def is_alloc(p):
        return (p[0] == "sub" and p[1][:2] == ["sp", "sp"]) or (p[0] == "stp" and p[1][:2] == ["x29", "x30"])

    # a frame of 4 KB or more, the 64-byte x0-x7 home of a variadic
    # function included, touches every page below the entry sp before
    # any allocation
    probed = any(p[0] == "ldr" and p[1] == ["xzr", "[x17]"] for p in insns)
    if probed:
        pj = next(j for j, p in enumerate(insns) if p[0] == "ldr" and p[1] == ["xzr", "[x16]"])
        if any(is_alloc(p) for p in insns[:pj]):
            fail("%s: allocation before the end of the probe loop" % name)
        if insns[0][0] != "mov" or insns[0][1][0] != "x16":
            fail("%s: probe does not start the prologue" % name)
        x16 = 0
        for p in insns[:pj]:
            if p[0] == "mov" and p[1][0] == "x16" and p[1][1] != "sp":
                x16 = imm(p[1][1])
            if p[0] == "movk" and p[1][0] == "x16":
                x16 |= imm(p[1][1]) << int(p[1][2].split("#")[1])
        if x16 != fr.total:
            fail("%s: probed %d bytes, allocated %d" % (name, x16, fr.total))
        if fr.total < want_probe_min:
            fail("%s: probe in a %d-byte frame" % (name, fr.total))
    else:
        if fr.total >= want_probe_min:
            fail("%s: %d-byte frame without page probes" % (name, fr.total))
        if not is_alloc(insns[0]):
            fail("%s: instruction before the first allocation: %s" % (name, insns[0]))
    # epilogues
    cs_saved = {r for r in fr.saves if r in CS_X | CS_D}
    nret = 0
    j = 0
    epis = []
    epi_idx = set()
    while j < len(rest):
        l = rest[j]
        if seh and l == ".seh_startepilogue":
            e = next(t for t in range(j, len(rest)) if rest[t] == ".seh_endepilogue")
            seq = rest[j + 1:e]
            if rest[e + 1] != "ret":
                fail("%s: .seh_endepilogue not followed by ret" % name)
            epis.append(seq)
            epi_idx.update(range(j, e + 2))
            nret += 1
            j = e + 2
            continue
        if l.startswith("ret") and l.split(None, 1)[0] == "ret":
            if seh:
                fail("%s: ret outside an epilogue" % name)
            # walk back over the deallocation to `ldp x29, x30`, then
            # over the callee-save restores (and a dynalloc `mov sp, x29`)
            t = j
            while t > 0:
                q = split_insn(rest[t - 1])
                if q is None:
                    fail("%s: no x29/x30 restore before ret" % name)
                t -= 1
                if q[0] == "ldp" and q[1][:2] == ["x29", "x30"]:
                    break
                if not is_frame_insn(q[0], q[1]):
                    fail("%s: unexpected instruction in the epilogue: %s" % (name, rest[t].strip()))
            while t > 0:
                q = split_insn(rest[t - 1])
                if q is None or not (q[0] in ("ldp", "ldr") and is_frame_insn(q[0], q[1])
                                     or (q[0] == "mov" and q[1] == ["sp", "x29"])):
                    break
                t -= 1
            epis.append(rest[t:j])
            epi_idx.update(range(t, j + 1))
            nret += 1
        j += 1
    if nret == 0 and not any(l.startswith("brk") and l.split(None, 1)[0] == "brk" for l in rest):
        fail("%s: no epilogue" % name)
    fr.epi_kinds = []
    for seq in epis:
        effs, kinds = check_seq(name, seq, seh, True)
        fr.epi_kinds.append(kinds)
        sp = -fr.total
        restored = {}
        for kind, v in effs:
            if kind == "setfp":
                continue
            if kind == "save":
                for r, o in v:
                    restored[r] = sp + o
            elif kind == "fplr_x":
                restored["x29"] = sp
                restored["x30"] = sp + 8
                sp += v
            elif kind == "alloc":
                sp += v
        if sp != 0:
            fail("%s: epilogue releases %d of %d bytes" % (name, sp + fr.total, fr.total))
        if restored != fr.saves:
            fail("%s: epilogue restores %s, prologue saved %s" % (name, sorted(restored.items()), sorted(fr.saves.items())))
    # body writes of callee-saved registers must be covered by saves
    for li, l in enumerate(rest):
        if li in epi_idx or l.startswith((".", "st", "cmp", "cmn", "tst", "b", "cb", "tb", "fcmp", "ret")):
            continue
        # Ordinary instructions write only their first operand. Keep full parsing
        # for paired loads, dynamic allocations and any non-canonical operand.
        if not l.startswith(("ldp", "sub")) and VOLATILE_DST.match(l):
            continue
        p = split_insn(l)
        if p and p[0] == "sub" and p[1][:2] == ["sp", "sp"] and X_REG.match(p[1][2]):
            fail("%s: unprobed dynamic allocation: %s" % (name, l.strip()))
        if not p or not p[1]:
            continue
        op, ops = p
        dsts = [ops[0]]
        if op == "ldp":
            dsts.append(ops[1])
        for d in dsts:
            r = d.lower()
            fp = FP_REG.match(r)
            if GP_REG.match(r) and 19 <= int(r[1:]) <= 28:
                r = "x" + r[1:]
            elif fp and 8 <= int(fp.group(1)) <= 15:
                r = "d" + fp.group(1)
            else:
                if r in ("x29", "w29", "sp") and not (op in ("sub", "add") and r == "sp"):
                    if not (op == "mov" and ops in (["sp", "x29"], ["sp", "x17"])):
                        fail("%s: body writes %s: %s" % (name, r, l.strip()))
                continue
            if r not in cs_saved:
                fail("%s: body writes callee-saved %s without saving it: %s" % (name, r, l.strip()))
    return fr, pro, epis


def cmd_asm(path, seh):
    text = open(path).read()
    elf_tokens = (".type", ".size", ".note.GNU-stack", "@progbits", "@function")
    if any(token in text for token in elf_tokens) and ELF.search(DATA_ASCII.sub("", text)):
        fail("%s: ELF directive in arm64_win text" % path)
    if seh != (".seh_proc" in text):
        fail("%s: .seh_* directives %s" % (path, "missing" if seh else "present without --seh"))
    fns = functions(text)
    if not fns:
        fail("%s: no functions" % path)
    nprobe = 0
    for name, lines in fns:
        fr, pro, _ = check_function(name, lines, seh)
        if any("ldr" in l and PROBE.search(l) for l in pro):
            nprobe += 1
    print("[ok] %s: %d arm64_win functions (%d probed frames), seh=%d" % (path, len(fns), nprobe, int(seh)))
    return fns


# ---------------------------------------------------------------- COFF --

class Coff:
    BIGOBJ_CLSID = bytes([
        0xC7, 0xA1, 0xBA, 0xD1, 0xEE, 0xBA, 0xA9, 0x4B,
        0xAF, 0x20, 0xFA, 0xF6, 0x6A, 0xA4, 0xDC, 0xB8,
    ])

    def __init__(self, data, machine=0xAA64):
        self.d = data
        sig1, sig2 = struct.unpack_from("<HH", data, 0)
        self.bigobj = (sig1 == 0 and sig2 == 0xFFFF)
        if self.bigobj:
            _, _, ver, self.machine, _, clsid, _, _, _, _, nsec, symoff, nsym = struct.unpack_from(
                "<HHHHI16sIIIIIII", data, 0
            )
            if ver != 2 or clsid != self.BIGOBJ_CLSID:
                fail("invalid COFF BIGOBJ header (ver=%d)" % ver)
            sec_base, sym_sz = 56, 20
        else:
            (self.machine, nsec, _, symoff, nsym, opt, _) = struct.unpack_from("<HHIIIHH", data, 0)
            sec_base, sym_sz = 20 + opt, 18
        if self.machine != machine:
            fail("COFF machine 0x%04x, want 0x%04x" % (self.machine, machine))
        self.secs = []
        for i in range(nsec):
            o = sec_base + 40 * i
            raw = data[o:o + 8]
            sz, ptr, rel, _, nrel, _, chars = struct.unpack_from("<IIIIHHI", data, o + 16)
            self.secs.append({"rawname": raw, "size": sz, "ptr": ptr, "rel": rel, "nrel": nrel, "chars": chars})
        strtab = symoff + sym_sz * nsym
        self.strtab = strtab
        for s in self.secs:
            s["name"] = self.name(s["rawname"])
        self.syms = []
        i = 0
        while i < nsym:
            o = symoff + sym_sz * i
            nm = self.name(data[o:o + 8])
            if self.bigobj:
                val, sec, typ, cls, naux = struct.unpack_from("<IiHBB", data, o + 8)
            else:
                val, sec, typ, cls, naux = struct.unpack_from("<IhHBB", data, o + 8)
            self.syms.append({"name": nm, "value": val, "sec": sec, "class": cls, "type": typ})
            for _ in range(naux):
                self.syms.append(None)
            i += 1 + naux

    def name(self, raw):
        if raw[:4] == b"\0\0\0\0" and raw != b"\0" * 8:
            off = struct.unpack_from("<I", raw, 4)[0]
            e = self.d.index(b"\0", self.strtab + off)
            return self.d[self.strtab + off:e].decode()
        if raw[:1] == b"/":
            off = int(raw[1:].rstrip(b"\0"))
            e = self.d.index(b"\0", self.strtab + off)
            return self.d[self.strtab + off:e].decode()
        return raw.rstrip(b"\0").decode()

    def relocs(self, s):
        out = []
        nrel = s["nrel"]
        start = 0
        if (s["chars"] & 0x01000000) and nrel == 0xFFFF:
            nrel = struct.unpack_from("<I", self.d, s["rel"])[0]
            start = 1
        for i in range(start, nrel):
            va, si, typ = struct.unpack_from("<IIH", self.d, s["rel"] + 10 * i)
            out.append((va, self.syms[si], typ))
        return out

    def body(self, s):
        return self.d[s["ptr"]:s["ptr"] + s["size"]]


def decode_codes(b):
    """ARM64 unwind codes -> [(op, args, nbytes)] up to `end`."""
    out = []
    i = 0
    while i < len(b):
        c = b[i]
        if c < 0x20:
            out.append(("alloc", (c & 0x1F) * 16, 1)); i += 1
        elif c < 0x40:
            out.append(("save_r19r20_x", (c & 0x1F) * 8, 1)); i += 1
        elif c < 0x80:
            out.append(("save_fplr", (c & 0x3F) * 8, 1)); i += 1
        elif c < 0xC0:
            out.append(("save_fplr_x", ((c & 0x3F) + 1) * 8, 1)); i += 1
        elif c < 0xC8:
            out.append(("alloc", (((c & 7) << 8) | b[i + 1]) * 16, 2)); i += 2
        elif c < 0xD0:
            w = (c << 8) | b[i + 1]
            x = (w >> 6) & 0xF
            z = w & 0x3F
            if c < 0xCC:
                out.append(("save_regp", ("x%d" % (19 + x), z * 8), 2))
            else:
                out.append(("save_regp_x", ("x%d" % (19 + x), (z + 1) * 8), 2))
            i += 2
        elif c < 0xD4:
            w = (c << 8) | b[i + 1]
            out.append(("save_reg", ("x%d" % (19 + ((w >> 6) & 0xF)), (w & 0x3F) * 8), 2)); i += 2
        elif c < 0xD6:
            w = (c << 8) | b[i + 1]
            out.append(("save_reg_x", ("x%d" % (19 + ((w >> 5) & 0xF)), ((w & 0x1F) + 1) * 8), 2)); i += 2
        elif c < 0xD8:
            w = (c << 8) | b[i + 1]
            out.append(("save_lrpair", ("x%d" % (19 + 2 * ((w >> 6) & 7)), (w & 0x3F) * 8), 2)); i += 2
        elif c < 0xDA:
            w = (c << 8) | b[i + 1]
            out.append(("save_fregp", ("d%d" % (8 + ((w >> 6) & 7)), (w & 0x3F) * 8), 2)); i += 2
        elif c < 0xDC:
            w = (c << 8) | b[i + 1]
            out.append(("save_fregp_x", ("d%d" % (8 + ((w >> 6) & 7)), ((w & 0x3F) + 1) * 8), 2)); i += 2
        elif c < 0xDE:
            w = (c << 8) | b[i + 1]
            out.append(("save_freg", ("d%d" % (8 + ((w >> 6) & 7)), (w & 0x3F) * 8), 2)); i += 2
        elif c == 0xDE:
            w = (c << 8) | b[i + 1]
            out.append(("save_freg_x", ("d%d" % (8 + ((w >> 5) & 7)), ((w & 0x1F) + 1) * 8), 2)); i += 2
        elif c == 0xE0:
            out.append(("alloc", ((b[i + 1] << 16) | (b[i + 2] << 8) | b[i + 3]) * 16, 4)); i += 4
        elif c == 0xE1:
            out.append(("set_fp", 0, 1)); i += 1
        elif c == 0xE2:
            out.append(("add_fp", b[i + 1] * 8, 2)); i += 2
        elif c == 0xE3:
            out.append(("nop", 0, 1)); i += 1
        elif c in (0xE4, 0xE5):
            out.append(("end", 0, 1)); return out
        elif c == 0xE6:
            out.append(("save_next", 0, 1)); i += 1
        else:
            fail("unsupported unwind code 0x%02x" % c)
    fail("unwind codes without end")


CODE_KIND = {
    "alloc": "alloc", "save_fplr_x": "fplr_x", "set_fp": "setfp", "nop": "nop",
    "save_regp": "save", "save_reg": "save", "save_fregp": "save", "save_freg": "save",
    "save_next": "save",
}


def code_kinds(codes):
    return [CODE_KIND.get(c[0], c[0]) for c in codes if c[0] != "end"]


def replay(codes):
    """Codes in xdata (unwind) order -> (saves {reg: entry-relative off},
    total allocation, number of instruction codes)."""
    seq = [c for c in codes if c[0] != "end"]
    ninsn = len(seq)
    # expand save_next: it extends the next pair code in unwind order
    exp = []
    nnext = 0
    for op, a, _ in seq:
        if op == "save_next":
            nnext += 1
            continue
        if nnext:
            if op not in ("save_regp", "save_regp_x", "save_fregp", "save_fregp_x", "save_r19r20_x"):
                fail("save_next before %s" % op)
            if op == "save_r19r20_x":
                reg, off = "x19", 0
            else:
                reg, off = a
            pfx, n = reg[0], int(reg[1:])
            # pairs after the base, highest first (unwind order)
            for k in range(nnext, 0, -1):
                exp.append(("save_%sp" % ("f" if pfx == "d" else "reg"), ("%s%d" % (pfx, n + 2 * k), off + 16 * k)))
            nnext = 0
        exp.append((op, a))
    sp = 0
    saves = {}
    for op, a in exp:
        if op == "alloc":
            sp += a
        elif op in ("set_fp", "nop"):
            pass
        elif op == "save_fplr_x":
            saves["x29"] = sp
            saves["x30"] = sp + 8
            sp += a
        elif op == "save_fplr":
            saves["x29"] = sp + a
            saves["x30"] = sp + a + 8
        elif op in ("save_regp", "save_fregp"):
            r, o = a
            saves[r] = sp + o
            saves[r[0] + str(int(r[1:]) + 1)] = sp + o + 8
        elif op in ("save_reg", "save_freg"):
            r, o = a
            saves[r] = sp + o
        elif op in ("save_regp_x", "save_fregp_x"):
            r, o = a
            saves[r] = sp
            saves[r[0] + str(int(r[1:]) + 1)] = sp + 8
            sp += o
        elif op in ("save_reg_x", "save_freg_x"):
            r, o = a
            saves[r] = sp
            sp += o
        elif op == "save_r19r20_x":
            saves["x19"] = sp
            saves["x20"] = sp + 8
            sp += a
        else:
            fail("unexpected unwind op %s" % op)
    return {r: o - sp for r, o in saves.items()}, sp, ninsn


def insn_offsets(lines):
    """Byte offset of each line (instructions and .long data are 4 bytes)."""
    off = 0
    out = []
    for l in lines:
        out.append(off)
        if split_insn(l) or LONG.match(l):
            off += 4
    return out, off


def check_packed(fname, w, lines):
    """Packed unwind data (.pdata flag 1): LLVM packs only the canonical
    frames; qbe's packable frame is `stp x29, x30, [sp, #-N]!; mov x29, sp`
    with no callee saves (RegI = RegF = 0, no homing, CR = 3)."""
    flag = w & 3
    flen = ((w >> 2) & 0x7FF) * 4
    regf = (w >> 13) & 7
    regi = (w >> 16) & 0xF
    hbit = (w >> 20) & 1
    cr = (w >> 21) & 3
    fsz = ((w >> 23) & 0x1FF) * 16
    if flag != 1 or regf or regi or hbit or cr != 3:
        fail("%s: unexpected packed unwind data 0x%08x" % (fname, w))
    fr, pro, _ = check_function(fname, lines, True)
    body = [l for l in lines if l.strip() and not l.strip().startswith("/*")]
    _, size = insn_offsets(body)
    if flen != size:
        fail("%s: packed FunctionLength %d, text %d" % (fname, flen, size))
    if fr.saves != {"x29": -fsz, "x30": -fsz + 8} or fr.total != fsz or fr.ninsn != 2:
        fail("%s: packed frame %d (fp/lr only) != prologue %s / %d" % (fname, fsz, sorted(fr.saves.items()), fr.total))


def cmd_obj(objpath, asmpath):
    co = Coff(open(objpath, "rb").read())
    fns = {n: l for n, l in functions(open(asmpath).read())}
    # section of each function symbol (plus O(1) reverse map for section-relative .pdata)
    fsec = {}
    sec_to_fn = {}
    for s in co.syms:
        if s and s["name"] in fns and s["sec"] > 0:
            fsec[s["name"]] = (s["sec"], s["value"])
            sec_to_fn.setdefault((s["sec"], s["value"]), []).append(s["name"])
    if set(fsec) != set(fns):
        fail("COFF symbols %s != functions %s" % (sorted(fsec), sorted(fns)))
    pdatas = [s for s in co.secs if s["name"] == ".pdata"]
    seen = {}
    for p in pdatas:
        rel = {va: (sym, typ) for va, sym, typ in co.relocs(p)}
        b = co.body(p)
        for e in range(0, len(b), 8):
            w0, w1 = struct.unpack_from("<II", b, e)
            fsym, t0 = rel.get(e, (None, None))
            if fsym is None or t0 != 2:
                fail(".pdata entry without an ADDR32NB function relocation")
            fname = fsym["name"]
            if fname not in fns:
                # section-symbol relative: resolve through the section
                cands = sec_to_fn.get((fsym["sec"], w0), [])
                if len(cands) != 1:
                    fail(".pdata entry for unknown symbol %s" % fname)
                fname = cands[0]
            if fname in seen:
                fail("two .pdata entries for %s" % fname)
            if w1 & 3:
                check_packed(fname, w1, fns[fname])
                seen[fname] = ("packed", 1)
                continue
            xsym, t1 = rel.get(e + 4, (None, None))
            if xsym is None or t1 != 2:
                fail("%s: .pdata entry without an .xdata relocation" % fname)
            xs = co.secs[xsym["sec"] - 1]
            if xs["name"] != ".xdata":
                fail("%s: unwind info in %s" % (fname, xs["name"]))
            xd = co.body(xs)
            o = xsym["value"] + w1
            h = struct.unpack_from("<I", xd, o)[0]
            flen = (h & 0x3FFFF) * 4
            ver = (h >> 18) & 3
            xbit = (h >> 20) & 1
            ebit = (h >> 21) & 1
            nep = (h >> 22) & 0x1F
            ncw = (h >> 27) & 0x1F
            o += 4
            if nep == 0 and ncw == 0:
                h2 = struct.unpack_from("<I", xd, o)[0]
                nep = h2 & 0xFFFF
                ncw = (h2 >> 16) & 0xFF
                o += 4
            if ver != 0 or xbit:
                fail("%s: xdata version %d / exception-handler bit %d" % (fname, ver, xbit))
            scopes = []
            if not ebit:
                for k in range(nep):
                    sw = struct.unpack_from("<I", xd, o + 4 * k)[0]
                    scopes.append(((sw & 0x3FFFF) * 4, sw >> 22))
                o += 4 * nep
            codes_b = xd[o:o + 4 * ncw]
            lines = [l for l in fns[fname] if l.strip() and not l.strip().startswith("/*")]
            offs, size = insn_offsets(lines)
            sec = co.secs[fsec[fname][0] - 1]
            # Direct COFF (`qbe --obj`) retries `far=1` only when an imm19 branch actually
            # overflows +-1 MB, whereas the text path pre-selects `far=1` conservatively on
            # large functions: in that case `flen == sec["size"] < size` with shorter body
            # offsets while prologue/epilogue shapes and final `ret` stay exact.
            shrunk_by_near_br = (flen == sec["size"] and sec["size"] < size)
            if flen != sec["size"] or sec["size"] > size:
                fail("%s: unwind FunctionLength %d, text %d, section %d" % (fname, flen, size, sec["size"]))
            fr, pro, epis = check_function(fname, fns[fname], True)
            codes = decode_codes(codes_b)
            saves, total, ninsn = replay(codes)
            if saves != fr.saves or total != fr.total:
                fail("%s: unwind codes replay to saves %s / %d bytes, prologue does %s / %d bytes"
                     % (fname, sorted(saves.items()), total, sorted(fr.saves.items()), fr.total))
            if ninsn != fr.ninsn:
                fail("%s: %d prologue unwind codes for %d prologue instructions" % (fname, ninsn, fr.ninsn))
            # one code per prologue instruction, in reverse order, of the
            # same kind (a set_fp turned into a nop would mis-unwind a
            # dynamic allocation)
            if code_kinds(codes) != fr.kinds[::-1]:
                fail("%s: unwind codes %s do not describe the prologue %s"
                     % (fname, code_kinds(codes), fr.kinds[::-1]))
            # epilogue scopes: each starts at a .seh_startepilogue
            starts = []
            for k, l in enumerate(lines):
                if norm_dir(l) == ".seh_startepilogue":
                    starts.append(offs[k])
            if ebit:
                if len(starts) != 1:
                    fail("%s: E bit with %d epilogues" % (fname, len(starts)))
                ep_list = [(starts[0] if not shrunk_by_near_br else flen - 4 * (len(fr.epi_kinds[0]) + 1), nep)]
            else:
                ep_list = sorted(scopes)
                if shrunk_by_near_br:
                    # Relaxed check for near-branch shrinkage: body offsets differ from the
                    # far-branch text assembly, so verify scope count here and enforce exact
                    # per-epilogue code kinds, unwind replay, and `ret` opcode at start+4*eninsn below.
                    if len(ep_list) != len(starts):
                        fail("%s: epilogue scope count %d != text epilogues %d" % (fname, len(ep_list), len(starts)))
                elif [s for s, _ in ep_list] != sorted(starts):
                    fail("%s: epilogue scopes at %s, epilogues at %s" % (fname, [s for s, _ in ep_list], starts))
            sec_body = co.body(sec)
            for idx_ep, (start, ci) in enumerate(ep_list):
                if ci >= len(codes_b):
                    fail("%s: epilogue code index %d out of range" % (fname, ci))
                ecodes = decode_codes(codes_b[ci:])
                esaves, etotal, eninsn = replay(ecodes)
                k_ep = idx_ep if shrunk_by_near_br else (starts.index(start) if start in starts else -1)
                if k_ep < 0 or code_kinds(ecodes) != fr.epi_kinds[k_ep]:
                    fail("%s: epilogue codes %s do not describe the epilogue %s"
                         % (fname, code_kinds(ecodes), fr.epi_kinds[k_ep] if k_ep >= 0 else None))
                if esaves != fr.saves or etotal != fr.total:
                    fail("%s: epilogue at +%d unwinds %s / %d, frame is %s / %d"
                         % (fname, start, sorted(esaves.items()), etotal, sorted(fr.saves.items()), fr.total))
                ret_off = start + 4 * eninsn
                if ret_off < 0 or ret_off + 4 > len(sec_body) or struct.unpack_from("<I", sec_body, ret_off)[0] != 0xD65F03C0:
                    fail("%s: epilogue at +%d (ninsn=%d) does not end with ret in COFF .text" % (fname, start, eninsn))
            seen[fname] = (len(codes), len(ep_list))
    missing = set(fns) - set(seen)
    if missing:
        fail("functions without .pdata: %s" % sorted(missing))
    print("[ok] %s: machine 0xAA64, %d .pdata entries, every .xdata replays to its prologue and epilogues (%s)"
          % (objpath, len(seen), ", ".join("%s:%s codes/%d epi" % (n, c, e) for n, (c, e) in sorted(seen.items()))))


def cmd_pe(path, stack):
    d = open(path, "rb").read()
    if d[:2] != b"MZ":
        fail("%s: not an MZ image" % path)
    pe = struct.unpack_from("<I", d, 0x3C)[0]
    if d[pe:pe + 4] != b"PE\0\0":
        fail("%s: no PE signature" % path)
    machine, nsec = struct.unpack_from("<HH", d, pe + 4)
    opt = pe + 24
    magic = struct.unpack_from("<H", d, opt)[0]
    subsys = struct.unpack_from("<H", d, opt + 68)[0]
    reserve = struct.unpack_from("<Q", d, opt + 72)[0]
    if machine != 0xAA64:
        fail("%s: PE machine 0x%04x, want 0xAA64" % (path, machine))
    if magic != 0x20B:
        fail("%s: optional header magic 0x%x, want PE32+" % (path, magic))
    if subsys != 3:
        fail("%s: subsystem %d, want 3 (console)" % (path, subsys))
    if stack is not None and reserve != stack:
        fail("%s: SizeOfStackReserve %d, want %d" % (path, reserve, stack))
    print("[ok] %s: PE32+ machine 0xAA64 (ARM64), console, %d sections, stack reserve %d" % (path, nsec, reserve))


def cmd_elf(src, dst):
    """Same instructions as ELF (Linux ARM64 execution): COFF section
    directives become ELF ones, .linkonce / .seh_* are dropped."""
    out = []
    for ln in open(src).read().split("\n"):
        s = ln.strip()
        if s.startswith((".seh_", ".linkonce")):
            continue
        m = COFF_SECTION.match(s)
        if m:
            kind, sym = m.group(1), m.group(2) or m.group(4) or ""
            flags = {"text": '"ax",%progbits', "data": '"aw",%progbits', "bss": '"aw",%nobits', "rdata": '"a",%progbits'}[kind]
            ename = {"rdata": ".rodata"}.get(kind, "." + kind)
            ln = ".section %s%s,%s" % (ename, "." + sym if sym else "", flags)
        elif s.startswith(".section .rdata") or s.startswith(".section .rodata"):
            ln = ".section .rodata"
        out.append(ln)
    open(dst, "w").write("\n".join(out))


def cmd_pdata_count(path):
    """Number of .pdata entries of a PE image."""
    d = open(path, "rb").read()
    pe = struct.unpack_from("<I", d, 0x3C)[0]
    nsec, = struct.unpack_from("<H", d, pe + 6)
    optsz, = struct.unpack_from("<H", d, pe + 20)
    for i in range(nsec):
        o = pe + 24 + optsz + 40 * i
        if d[o:o + 8].rstrip(b"\0") == b".pdata":
            vsz = struct.unpack_from("<I", d, o + 8)[0]
            print(vsz // 8)
            return
    print(0)


def main(av):
    if len(av) >= 2 and av[0] == "asm":
        cmd_asm(av[1], "--seh" in av[2:])
    elif len(av) == 3 and av[0] == "obj":
        cmd_obj(av[1], av[2])
    elif len(av) == 3 and av[0] == "elf":
        cmd_elf(av[1], av[2])
    elif len(av) == 2 and av[0] == "pdata-count":
        cmd_pdata_count(av[1])
    elif len(av) >= 2 and av[0] == "pe":
        st = int(av[av.index("--stack") + 1]) if "--stack" in av else None
        cmd_pe(av[1], st)
    else:
        print(__doc__, file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main(sys.argv[1:])
