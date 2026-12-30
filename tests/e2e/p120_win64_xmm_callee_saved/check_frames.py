"""Structural check of Win64 frames in `qbe -t amd64_win` text.

usage: python3 -E check_frames.py WIN.s EXPECT.txt [--seh] [--all-nosave] [--report OUT]

With --seh (text of `qbe --seh -t amd64_win`) every .seh_* directive below
is required; without it the same layout must carry none of them.

A framed function (one with pushes, a frame, saved xmm or %rbp) must be

    .seh_proc NAME
    [movq %rcx/%rdx/%r8/%r9, 0x8..0x20(%rsp)]              vararg homes
    [pushq %rbp; .seh_pushreg %rbp]
    {pushq %R; .seh_pushreg %R}                            GPRs
    [probe loop on %r10 / %r11 (frames >= 4096)]
    [subq $F, %rsp; .seh_stackalloc F; [orq $0, (%rsp)]]   orq iff F >= 4000
    [leaq 112(%rsp), %rbp; .seh_setframe %rbp, 112]        iff %rbp pushed
    {movups %xmmN, OFF(%rsp); .seh_savexmm %xmmN, OFF}
    .seh_endprologue
    ... body ...
    .seh_endproc                                           last line

with (8 + 8 * pushes + F) % 16 == 0 (%rsp 16-byte aligned after the
prologue), xmm save offsets 16-byte aligned, strictly increasing, pairwise
disjoint 16-byte cells inside [0, F); the saved set equal to the xmm6..xmm15
the body uses (nothing missing, nothing redundant); no body access to the
frame base overlapping a save cell (access widths from the mnemonic,
implicit zero and indexed displacements); before every `ret`: the same
register / offset restores from the frame base, then `leaq F-112(%rbp), %rsp`
(rbp frames; the only way out after a dynamic `subq %R, %rsp`) or
`addq $F, %rsp` (equal to the prologue's F), the pops mirroring the pushes,
`popq %rbp`. A frameless function has none of it and touches no xmm6..15.
EXPECT.txt tokens per function: save6-14, save15, nosave, rsp, rbp, chkstk,
div15 / swap15 / copy15 (the xmm15 scratch form). --report writes
`name base npush nclob F nxmm` per function. Exits 1 on the first violation.
"""
import re
import sys

HI = set(range(6, 16))
FP = 112  # %rbp - %rsp after the prologue of an %rbp frame (WinFpOff)
GPR = {'rbx', 'r12', 'r13', 'r14', 'r15', 'rsi', 'rdi'}
FN_LABEL_RE = re.compile(r'^([A-Za-z_][\w.]*):$')
VARARG_RE = re.compile(r'^movq %(rcx|rdx|r8|r9), 0x[0-9a-f]+\(%rsp\)$')
PUSH_RE = re.compile(r'^pushq %\w+$')
PROBE_RE = re.compile(r'^leaq -(\d+)\(%rsp\), %r10$')
SUBQ_RE = re.compile(r'^subq \$(\d+), %rsp$')
DYN_RE = re.compile(r'^subq %\w+, %rsp$')
RSP_MOVE_RE = re.compile(r'^(sub|add)q .*, %rsp$')
POP_RE = re.compile(r'^popq %\w+$')
MOVSZ_RE = re.compile(r'^mov[sz]([bwl])[wlq]$')
DIV15_RE = re.compile(r'^movsd %xmm(\d+), %xmm15$')
SWAP15_B_RE = re.compile(r'^movsd %xmm(\d+), %xmm(\d+)$')
SWAP15_C_RE = re.compile(r'^movsd %xmm15, %xmm(\d+)$')
COPY15_A_RE = re.compile(r'^movsd -?\d+\(%r[bs]p\), %xmm15$')
COPY15_B_RE = re.compile(r'^movsd %xmm15, -?\d+\(%r[bs]p\)$')
XRE = re.compile(r'%xmm(\d+)\b')
SAVE = re.compile(r'^movups %xmm(\d+), (\d+)\(%rsp\)$')
LOAD = re.compile(r'^movups (-?\d+)\(%(rsp|rbp)\), %xmm(\d+)$')
MEM = re.compile(r'(-?(?:0x[0-9a-f]+|\d+))?\(%(rsp|rbp)(?:,%\w+,\d)?\)')


class CheckError(Exception):
    pass


def fail(fn, msg):
    raise CheckError(f'FAIL: check_frames {fn}: {msg}')


def functions(path):
    cur, body = None, []
    fn_match = FN_LABEL_RE.match
    with open(path) as f:
        for raw in f:
            line = raw.strip()
            if not line:
                continue
            c = line[0]
            if cur is None:
                if c != 'L' and c != '/' and c != '.' and line[-1] == ':':
                    m = fn_match(line)
                    if m:
                        cur, body = m.group(1), []
                continue
            if c == '/':
                if line.startswith('/* end function'):
                    yield cur, body
                    cur = None
                elif line.startswith('/* end data'):
                    cur = None
                elif line.startswith('/*'):
                    continue
                else:
                    body.append(line)
            else:
                body.append(line)


_WIDTH_CACHE = {}
_SUFFIX_WIDTH = {'b': 1, 'w': 2, 'l': 4, 'q': 8}
_MOVSZ_WIDTH = {'b': 1, 'w': 2, 'l': 4}


def width(op):
    w = _WIDTH_CACHE.get(op)
    if w is not None:
        return w
    if op.endswith(('ups', 'aps', 'dqu', 'dqa')):
        w = 16
    elif op.endswith('sd') or op in ('ucomisd', 'comisd'):
        w = 8
    elif op.endswith('ss') or op in ('ucomiss', 'comiss'):
        w = 4
    else:
        m = MOVSZ_RE.match(op)
        if m:
            w = _MOVSZ_WIDTH[m.group(1)]
        elif op.startswith('cvt'):
            w = 8 if op.endswith('q') or op.endswith('sd') else 4
        else:
            w = _SUFFIX_WIDTH.get(op[-1], 8)
    _WIDTH_CACHE[op] = w
    return w


def accesses(line, base):
    op = line.split()[0]
    w = width(op)
    fp = FP if base == 'rbp' else 0
    for disp, b in MEM.findall(line):
        if b != base:
            continue
        d = (int(disp, 0) if disp else 0) + fp
        yield d, d + w


SEH = False


def check(fn, ins, need, seh_mode=None):
    use_seh = SEH if seh_mode is None else seh_mode

    def at(k):
        return ins[k] if k < len(ins) else ''

    def seh(k, text, msg):
        # the directive at k with --seh (k + 1), none without (k)
        if not use_seh:
            return k
        if at(k) != text:
            fail(fn, msg)
        return k + 1

    k = 0
    framed = at(0) == f'.seh_proc {fn}'
    if framed:
        k += 1
    if at(k) == 'endbr64':
        fail(fn, 'unexpected endbr64 on amd64_win')
    vararg = False
    while VARARG_RE.match(at(k)):
        vararg = True
        k += 1
    base, pushes = 'rsp', []
    if (framed or not use_seh) and at(k) == 'pushq %rbp':
        base = 'rbp'
        k = seh(k + 1, '.seh_pushreg %rbp', 'pushq %rbp without .seh_pushreg')
    while PUSH_RE.match(at(k)):
        r = at(k).split('%')[1]
        if r not in GPR:
            fail(fn, f'push of {r}')
        pushes.append(r)
        k = seh(k + 1, f'.seh_pushreg %{r}', f'pushq %{r} without .seh_pushreg')
    fsz, chk = 0, False
    m = PROBE_RE.match(at(k))
    if m:
        chk = True
        want = ['movq %rsp, %r11', None, 'subq $4096, %r11', 'cmpq %r10, %r11',
                None, 'orq $0, (%r11)', None, None]
        for j, w in enumerate(want):
            if w is not None and at(k + 1 + j) != w:
                fail(fn, f'bad stack probe: {at(k + 1 + j)!r}')
        probe = int(m.group(1))
        k += 9
        if at(k) != f'subq ${probe}, %rsp':
            fail(fn, f'probe of {probe} not followed by the allocation')
    m = SUBQ_RE.match(at(k))
    if m:
        fsz = int(m.group(1))
        k = seh(k + 1, f'.seh_stackalloc {fsz}', 'subq without .seh_stackalloc')
        if at(k) == 'orq $0, (%rsp)':
            k += 1
        elif fsz >= 4000:
            fail(fn, f'frame {fsz} without its last-page probe')
    if fsz >= 4096 and not chk:
        fail(fn, f'frame {fsz} without stack probe')
    if base == 'rbp':
        if at(k) != f'leaq {FP}(%rsp), %rbp':
            fail(fn, f'rbp frame without leaq {FP}(%rsp), %rbp')
        k = seh(k + 1, f'.seh_setframe %rbp, {FP}', 'leaq to %rbp without .seh_setframe')
    saves = []
    save_match = SAVE.match
    while True:
        sm = save_match(at(k))
        if not sm:
            break
        r, off = int(sm.group(1)), int(sm.group(2))
        saves.append((r, off))
        k = seh(k + 1, f'.seh_savexmm %xmm{r}, {off}',
                f'xmm{r} save without matching .seh_savexmm')
    if not use_seh:
        for line in ins[:k]:
            if line[0] == '.' and line.startswith('.seh_'):
                fail(fn, f'{line!r} without --seh')
        framed = bool(base == 'rbp' or pushes or fsz or saves)
        body = ins[k:]
    elif framed:
        if at(k) != '.seh_endprologue':
            fail(fn, f'no .seh_endprologue (got {at(k)!r})')
        k += 1
        if ins[-1] != '.seh_endproc':
            fail(fn, 'no .seh_endproc at the end')
        body = ins[k:-1]
    else:
        body = ins[k:]
    npush = len(pushes) + (base == 'rbp')
    if not framed:
        if vararg:
            fail(fn, 'vararg without frame')
        if pushes or fsz or saves or base == 'rbp':
            fail(fn, 'frame without .seh_proc')
    elif (8 + 8 * npush + fsz) % 16:
        fail(fn, f'%rsp misaligned after prologue: {npush} pushes + {fsz}')
    regs = [r for r, _ in saves]
    if regs != sorted(set(regs)):
        fail(fn, f'save order / duplicates {regs}')
    offs = [o for _, o in saves]
    for a, b in zip(offs, offs[1:]):
        if b < a + 16:
            fail(fn, f'xmm save cells overlap or are unordered: {offs}')
    for r, o in saves:
        if r not in HI:
            fail(fn, f'saved volatile xmm{r}')
        if o % 16:
            fail(fn, f'xmm{r} save offset {o} not 16-byte aligned')
        if not (0 <= o and o + 16 <= fsz):
            fail(fn, f'xmm{r} save {o} outside [0, {fsz})')
    cells = [(o, o + 16) for _, o in saves]
    has_cells = bool(cells)
    is_rsp_base = base == 'rsp'
    base_tok = '%rsp' if is_rsp_base else '%rbp'
    fp_off = 0 if is_rsp_base else FP
    add_fsz = f'addq ${fsz}, %rsp'
    used = set()
    dyn = False
    has_call = False
    nload = 0
    rets = []
    stray_movups = None
    load_match = LOAD.match
    xre_findall = XRE.findall
    dyn_match = DYN_RE.match
    rsp_move_match = RSP_MOVE_RE.match
    mem_findall = MEM.findall
    rets_append = rets.append
    used_update = used.update
    w_cache = _WIDTH_CACHE
    for idx, line in enumerate(body):
        c = line[0]
        if c == '.':
            if line.startswith('.seh_'):
                fail(fn, f'{line!r} without --seh' if not use_seh else f'stray {line!r}')
        elif c == 'r' and line == 'ret':
            rets_append(idx)
            continue
        elif c == 'm' and line.startswith('movups ') and load_match(line):
            nload += 1
            continue
        if '%xmm' in line:
            xs = [int(x) for x in xre_findall(line)]
            used_update(xs)
            if c == 'm' and stray_movups is None and line.startswith('movups'):
                for x in xs:
                    if x >= 6:
                        stray_movups = line
                        break
        elif c == 'c' and line.startswith('callq '):
            has_call = True
        if '%rsp' in line:
            if c == 's' and dyn_match(line):
                dyn = True
            if is_rsp_base and line != add_fsz and (c == 's' or c == 'a') and rsp_move_match(line):
                fail(fn, f'%rsp moved in an %rsp frame: {line!r}')
        if has_cells and base_tok in line:
            op = line.split(None, 1)[0]
            w = w_cache.get(op)
            if w is None:
                w = width(op)
            for disp, b in mem_findall(line):
                if b != base:
                    continue
                d = (int(disp, 0) if disp else 0) + fp_off
                hi = d + w
                for clo, chi in cells:
                    if d < chi and clo < hi:
                        fail(fn, f'body access {line!r} overlaps the xmm save area')
    used &= HI
    if set(regs) != used:
        fail(fn, f'saved {sorted(regs)} but body uses {sorted(used)}')
    if dyn and base != 'rbp':
        fail(fn, 'dynamic allocation without %rbp')
    if base == 'rsp' and has_call and fsz < 32:
        fail(fn, f'non-leaf %rsp frame too small for Win64 shadow space: {fsz}')
    if not rets:
        fail(fn, 'no ret')
    for i in rets:
        j = i - 1
        if base == 'rbp':
            if body[j] != 'popq %rbp':
                fail(fn, 'ret without popq %rbp')
            j -= 1
        pops = []
        while j >= 0 and POP_RE.match(body[j]):
            pops.append(body[j].split('%')[1])
            j -= 1
        if pops != pushes:
            fail(fn, f'pops {pops} do not mirror pushes {pushes}')
        if base == 'rbp':
            if body[j] != f'leaq {fsz - FP}(%rbp), %rsp':
                fail(fn, f'epilogue {body[j]!r} is not leaq {fsz - FP}(%rbp), %rsp')
            j -= 1
        elif fsz:
            if body[j] != add_fsz:
                fail(fn, f'epilogue {body[j]!r} does not free {fsz} bytes')
            j -= 1
        loads = []
        while j >= 0 and body[j].startswith('movups '):
            lm = LOAD.match(body[j])
            if not lm:
                break
            off, b, r = lm.groups()
            if b != base:
                fail(fn, f'restore relative to %{b} in a %{base} frame')
            loads.append((int(r), int(off) + (FP if base == 'rbp' else 0)))
            j -= 1
        if sorted(loads) != sorted(saves):
            fail(fn, f'restore before ret #{rets.index(i)} {sorted(loads)} '
                     f'!= saves {sorted(saves)}')
    if stray_movups is not None:
        fail(fn, f'stray {stray_movups!r}')
    if nload != len(saves) * len(rets):
        fail(fn, f'{nload} restores for {len(saves)} saves x {len(rets)} rets')
    for w in need:
        if w == 'save6-14' and not set(range(6, 15)) <= set(regs):
            fail(fn, f'expected xmm6..xmm14 saved, got {regs}')
        elif w == 'save15' and 15 not in regs:
            fail(fn, 'expected xmm15 saved')
        elif w == 'nosave' and regs:
            fail(fn, f'expected no xmm save, got {regs}')
        elif w in ('rsp', 'rbp') and base != w:
            fail(fn, f'expected %{w} frame, got %{base}')
        elif w == 'chkstk' and not chk:
            fail(fn, 'expected stack probe')
        elif w == 'div15':
            ok = any(DIV15_RE.match(body[i])
                     and body[i + 2] == 'divsd %xmm15, ' + body[i].split(',')[0][6:]
                     for i in range(len(body) - 2))
            if not ok:
                fail(fn, 'no Odiv xmm15 form')
        elif w == 'swap15':
            ok = False
            for i in range(len(body) - 2):
                a = DIV15_RE.match(body[i])
                b = SWAP15_B_RE.match(body[i + 1])
                c = SWAP15_C_RE.match(body[i + 2])
                if a and b and c and b.group(2) == a.group(1) and c.group(1) == b.group(1):
                    ok = True
            if not ok:
                fail(fn, 'no floating-point swap through xmm15')
        elif w == 'copy15':
            ok = any(COPY15_A_RE.match(body[i])
                     and COPY15_B_RE.match(body[i + 1])
                     for i in range(len(body) - 1))
            if not ok:
                fail(fn, 'no slot-to-slot copy through xmm15')
    return f'{fn} {base if framed else "none"} {npush} {len(pushes)} {fsz} {len(saves)}'


def run_args(argv, seh=None):
    args = list(argv)
    report = None
    if '--report' in args:
        report = args[args.index('--report') + 1]
        del args[args.index('--report'):args.index('--report') + 2]
    path = args[0]
    allno = '--all-nosave' in args
    use_seh = '--seh' in args if seh is None else seh
    if seh is None:
        global SEH
        SEH = use_seh
    args = [a for a in args if a != '--seh']
    need = {}
    if len(args) > 1 and args[1] != '--all-nosave':
        with open(args[1]) as ef:
            for line in ef:
                p = line.split()
                if p:
                    need[p[0]] = p[1:]
    rows = []
    for fn, ins in functions(path):
        rows.append(check(fn, ins, ['nosave'] if allno else need.get(fn, []), seh_mode=use_seh))
        need.pop(fn, None)
    if need:
        fail(' '.join(need), 'missing from the assembly')
    if not rows:
        fail(path, 'no function')
    if report:
        with open(report, 'w') as rf:
            rf.write('\n'.join(rows) + '\n')
    return len(rows)


def main(argv=None):
    try:
        nrows = run_args(sys.argv[1:] if argv is None else argv)
    except CheckError as e:
        print(str(e))
        sys.exit(1)
    print(f'check_frames: {nrows} functions OK')


if __name__ == '__main__':
    main()
