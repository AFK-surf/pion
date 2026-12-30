"""The Python halves of run_e2e.sh, one process each (process creation is the
slow part on Windows / MSYS2, so the checks are batched instead of one
interpreter per check).

usage:
  python3 -E p120_batch.py static DIR TMP QBE PIONC ROOT CLANG SKIP_SEED SAN_QBE RUN
      Everything that needs no C compiler, assembler or linker: the fixture
      (gen_il.py), section 1 (check_frames.py on the default and --seh text,
      the --seh text equal to the default but for its unwind lines, the 18
      checker mutants), the runtime mutants (and their ELF form on Linux),
      2b-direct (qbe --obj COFF unwind tables, no unwind by default, BIGOBJ),
      2c's frames and layout, 3 (benchmarks, seed, pionc --seh exactly for
      PION_WIN_ABI=msvc), 4 (ASan + UBSan QBE replay, when SAN_QBE is set),
      5 (amd64_sysv / xmm0..xmm5-only / mixed allocs on six targets, rega
      hints). QBE and pionc runs overlap in a bounded pool (min(cpus, 4)).
      Writes TMP/ncalls.
  python3 -E p120_batch.py verify CHECK ARGS... [CHECK ARGS...]...
      The checks of the files the C compiler, clang and lld-link produced,
      in the order given:
        coff WIN.s OBJ KEY         check_unwind.py --coff
        coff_lie WIN.s OBJ KEY     check_unwind.py --coff must fail with its own diagnostic
        nounwind OBJ KEY           check_unwind.py --no-unwind
        pelink KEY N ARGS...       check_unwind.py --pe-link with the next N arguments
        grep FILE REGEX KEY        a line of FILE matches REGEX
        nogrep FILE TEXT KEY       FILE does not contain TEXT
        same A B KEY               A and B are byte for byte equal
      KEY names the failure message (MSG below), so no argument carries a
      message MSYS2 could rewrite as a path.
"""
import contextlib
import gzip
import io
import os
import re
import runpy
import shutil
import struct
import subprocess
import sys
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait as futures_wait

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True  # no __pycache__ in the source tree
import check_frames  # noqa: E402
import check_unwind  # noqa: E402
import mutate  # noqa: E402


def fail(msg):
    sys.stderr.write(f'FAIL: p120 {msg}\n')
    sys.stdout.flush()
    sys.exit(1)


def run_script(name, *argv):
    """Run a generator / converter script as `python3 -E NAME ARGV...` would."""
    saved = sys.argv
    sys.argv = [os.path.join(HERE, name), *argv]
    try:
        runpy.run_path(os.path.join(HERE, name), run_name='__main__')
    finally:
        sys.argv = saved


def frames(argv):
    """check_frames.py ARGV: its success line, or its diagnostic and exit 1."""
    try:
        n = check_frames.run_args(argv)
    except check_frames.CheckError as e:
        print(str(e))
        sys.stdout.flush()
        sys.exit(1)
    print(f'check_frames: {n} functions OK')


def frames_rejects(argv):
    """`if python3 check_frames.py ARGV > /dev/null; then fail; fi`."""
    try:
        with contextlib.redirect_stdout(io.StringIO()):
            check_frames.run_args(argv)
    except Exception:
        return True
    return False


def unwind(fn, *args):
    """A check_unwind.py mode; returns False where the script exits non-zero."""
    try:
        fn(*args)
    except SystemExit as e:
        sys.stdout.flush()
        return e.code in (0, None)
    return True


def read(path):
    with open(path, 'rb') as f:
        return f.read()


def write(path, data):
    with open(path, 'wb') as f:
        f.write(data)


def proc(cmd, label, env=None):
    r = subprocess.run(cmd, capture_output=True, env=env)
    if r.returncode != 0:
        sys.stderr.write(r.stdout.decode('utf-8', 'replace'))
        sys.stderr.write(r.stderr.decode('utf-8', 'replace'))
        fail(label)


# ---------------------------------------------------------------------------- static

SEH_COMDAT = re.compile(rb'^(\.section \.(?:text|rdata|data|bss)),("[a-z]+"),one_only,([^,\r\n]+)(\r?\n)$')


def seh_minus_unwind_equals_default(winseh_s, win_s):
    # Normalize `--seh`'s inline COFF COMDAT (`.section .text,"xr",one_only,sym`)
    # to the default MinGW form (`.section .text$sym,"xr"` + `.linkonce one_only`)
    # and drop `.seh_*` and `.addrsig*` directives: every instruction in every
    # function must match, while `--seh` emits `.addrsig` and default does not.
    seh = []
    seh_has_addrsig = False
    with open(winseh_s, 'rb') as f:
        for ln in f:
            st = ln.lstrip()
            if st.startswith(b'.seh_'):
                continue
            if st.startswith(b'.addrsig'):
                seh_has_addrsig = True
                continue
            m = SEH_COMDAT.match(ln)
            if m:
                nl = m.group(4)
                seh.append(m.group(1) + b'$' + m.group(3) + b',' + m.group(2) + nl)
                seh.append(b'.linkonce one_only' + nl)
            else:
                seh.append(ln)
    base = []
    base_has_addrsig = False
    with open(win_s, 'rb') as f:
        for ln in f:
            if ln.lstrip().startswith(b'.addrsig'):
                base_has_addrsig = True
            base.append(ln)
    return seh_has_addrsig and not base_has_addrsig and seh == base


def checker_mutants(tmp, expect):
    batches = [
        (os.path.join(tmp, 'win.s'), '', [],
         ['norestore', 'nosave15', 'moved', 'overlap', 'badadd', 'badlea', 'nodynreset', 'misalign', 'nosave']),
        (os.path.join(tmp, 'winseh.s'), '_seh', ['--seh'],
         ['norestore', 'nosave15', 'moved', 'overlap', 'badadd', 'badlea', 'nodynreset', 'nosehpush', 'misalign', 'sehlie', 'fplie', 'nosave']),
    ]
    nmut = 0
    for src, sfx, mode_flags, kinds in batches:
        for k in kinds:
            dst = os.path.join(tmp, f'mut_{k}{sfx}.s')
            mutate.mutate_file(k, src, dst)
            try:
                check_frames.run_args([dst, expect] + mode_flags)
            except check_frames.CheckError as e:
                if not str(e).startswith('FAIL: check_frames'):
                    sys.exit(f'FAIL: p120 mutant {k}{sfx}: no checker diagnostic: {e}')
                nmut += 1
            else:
                sys.exit(f'FAIL: p120 check_frames.py accepted mutant {k}{sfx}')
    return nmut


def runtime_mutant(win_s, out_s):
    # one xmm6 restore of p120_leaf dropped
    out, on, dropped = [], False, False
    with open(win_s, 'r', newline='') as f:
        for ln in f:
            s = ln.rstrip('\r\n')
            if s == 'p120_leaf:':
                on = True
            if on and not dropped and re.fullmatch(r'\tmovups -?\d+\(%rbp\), %xmm6', s):
                dropped = True
                continue
            out.append(ln)
    if not dropped:
        return False
    with open(out_s, 'w', newline='') as f:
        f.writelines(out)
    return True


def bigobj(qbe, ssa, obj):
    with open(ssa, 'w', newline='\n') as f:
        for i in range(22000):
            f.write(f"export function w $bf{i}() {{\n@s\n\tcall $ext()\n\tret {i & 7}\n}}\n")
    subprocess.run([qbe, '--seh', '-t', 'amd64_win', '--obj', '-o', obj, ssa], check=True)
    hdr = read(obj)[:64]
    sig1, sig2, ver, mach = struct.unpack_from('<HHHH', hdr, 0)
    nsecs, _psym, _nsyms = struct.unpack_from('<III', hdr, 44)
    assert (sig1, sig2, ver, mach) == (0, 0xffff, 2, 0x8664), (sig1, sig2, ver, mach)
    # 22,000 functions * 3 sections (.text/.xdata/.pdata) + 1 .llvm_addrsig
    assert nsecs == 66001, nsecs


def bigobj_section_boundary(qbe, tmp):
    ssa = os.path.join(tmp, 'bigobj_boundary.ssa')
    obj = os.path.join(tmp, 'bigobj_boundary.obj')
    symbol = 'coff_boundary_data'
    with open(ssa, 'w', newline='\n') as f:
        for i in range(32767):
            f.write(f'data $coff_boundary_{i} = {{ w 1 }}\n')
        f.write(f'export data ${symbol} = {{ w 42 }}\n')
    subprocess.run([qbe, '-t', 'amd64_win', '--obj', '-o', obj, ssa], check=True)
    hdr = read(obj)[:56]
    assert struct.unpack_from('<HHHH', hdr) == (0, 0xffff, 2, 0x8664)
    nsecs, = struct.unpack_from('<I', hdr, 44)
    assert 32768 <= nsecs <= 32900, nsecs

    for name in ('x86_64-w64-mingw32-ld', 'ld'):
        ld = shutil.which(name)
        if ld is None:
            continue
        probe = subprocess.run([ld, '-V'], capture_output=True, text=True)
        if 'i386pep' not in probe.stdout.split():
            continue
        user_ssa = os.path.join(tmp, 'bigobj_user.ssa')
        user_obj = os.path.join(tmp, 'bigobj_user.obj')
        linked = os.path.join(tmp, 'bigobj_linked.obj')
        with open(user_ssa, 'w', newline='\n') as f:
            f.write(f'export data $coff_boundary_ref = {{ l ${symbol} }}\n')
        subprocess.run([qbe, '-t', 'amd64_win', '--obj', '-o', user_obj, user_ssa],
                       check=True)
        subprocess.run([ld, '-m', 'i386pep', '-r', f'--require-defined={symbol}',
                        '-o', linked, obj, user_obj], check=True)
        break


def addrsig_quoted_and_uleb(qbe, tmp):
    ssa = os.path.join(tmp, 'addrsig_qu.ssa')
    asm_s = os.path.join(tmp, 'addrsig_qu.s')
    obj = os.path.join(tmp, 'addrsig_qu.obj')
    with open(ssa, 'w', newline='\n') as f:
        for i in range(60):
            f.write(f"export function w $qfn_{i}(w %x) {{\n@s\n\t%r =w add %x, {i}\n\tret %r\n}}\n")
        f.write('data $qp = { l $"foo bar" }\n')
        f.write('export function w $"foo bar"(w %x) {\n@s\n\t%r =w add %x, 42\n\tret %r\n}\n')
        f.write('export function w $"code addr"(w %x) {\n@s\n\t%r =w add %x, 43\n\tret %r\n}\n')
        f.write('export function l $qentry() {\n@s\n\t%p =l copy $qp\n\t%c =l copy $"code addr"\n\t%r =l add %p, %c\n\tret %r\n}\n')
    subprocess.run([qbe, '--seh', '-t', 'amd64_win', '-o', asm_s, ssa], check=True)
    asm = open(asm_s, 'r', encoding='utf-8').read()
    for want in ('.addrsig_sym "foo bar"', '.addrsig_sym "code addr"', '.addrsig_sym qp'):
        assert want in asm, want
    subprocess.run([qbe, '--seh', '-t', 'amd64_win', '--obj', '-o', obj, ssa], check=True)
    b = read(obj)
    _mach, nsec, _, ptr_sym, nsym, sz_opt, _ = struct.unpack_from('<HHIIIHH', b, 0)
    assert sz_opt == 0
    str_base = ptr_sym + nsym * 18
    strtab = b[str_base:str_base + struct.unpack_from('<I', b, str_base)[0]]
    def rname(rn):
        if rn[:4] == b'\0\0\0\0':
            o = struct.unpack_from('<I', rn, 4)[0]
            return strtab[o:strtab.index(b'\0', o)].decode()
        return rn.rstrip(b'\0').decode()
    snames, i = {}, 0
    while i < nsym:
        so = ptr_sym + i * 18
        naux = b[so + 17]
        snames[i] = rname(b[so:so + 8])
        i += 1 + naux
    raw = None
    for s in range(nsec):
        off = 20 + s * 40
        rn = b[off:off + 8]
        nm = strtab[int(rn.rstrip(b'\0')[1:]):strtab.index(b'\0', int(rn.rstrip(b'\0')[1:]))].decode() if rn.startswith(b'/') else rn.rstrip(b'\0').decode()
        if nm == '.llvm_addrsig':
            _, _, sz, ptr, _, _, _, _, sch = struct.unpack_from('<IIIIIIHHI', b, off + 8)
            assert sch == 0x00100800, hex(sch)
            raw = b[ptr:ptr + sz]
    assert raw is not None and any(x >= 0x80 for x in raw), raw
    idxs, pos = [], 0
    while pos < len(raw):
        v, sh = 0, 0
        while True:
            c = raw[pos]; pos += 1
            v |= (c & 0x7f) << sh
            if not (c & 0x80):
                break
            sh += 7
        idxs.append(v)
    names = {snames[k] for k in idxs}
    assert any(k >= 128 for k in idxs), idxs
    for want in ('foo bar', 'code addr', 'qp'):
        assert want in names, (want, names)


def adv_layout(adv_s):
    text = open(adv_s).read()

    def body(fn):
        m = re.search(rf'^{fn}:\n(.*?)/\* end function', text, re.M | re.S)
        assert m, f"missing {fn}"
        return m.group(1)

    # 1. Small structs at args 5..8 must use 8-byte slots (32/40/48/56(%rsp)) and
    #    the live alloc16 local must sit at >= 64(%rsp) (no overlap).
    sr = body('adv_small_structs_rsp')
    for off in (32, 40, 48, 56):
        if f'{off}(%rsp)' not in sr:
            raise SystemExit(f"adv_small_structs_rsp missing {off}(%rsp) stack slot")
    # 2. Both 24-byte indirect copies in adv_agg24_rsp and adv_agg24_vararg (%rbp = %rsp + 112)
    #    must be 16-byte aligned: the copies passed to ext_agg24_stack (stored into
    #    32/40(%rsp)).
    for fn in ('adv_agg24_rsp', 'adv_agg24_vararg'):
        b = body(fn)
        call_idx = b.index('callq ext_agg24_stack')
        pre = b[max(0, call_idx - 500):call_idx]
        copy_offs = [int(x) for x in re.findall(r'leaq (-?\d+)\(%rbp\), %r\w+\n\tmovq %r\w+, (?:-80|-72)\(%rbp\)', pre)]
        if len(copy_offs) < 2 or any(o % 16 != 0 for o in copy_offs):
            raise SystemExit(f"{fn} indirect aggregate copy offsets misaligned: {copy_offs}")


def awk_range(lines, start_re, end_re):
    """awk '/START/,/END/'."""
    out, on = [], False
    for ln in lines:
        if not on and re.search(start_re, ln):
            on = True
        if on:
            out.append(ln)
            if re.search(end_re, ln):
                on = False
    return out


def mix_alignment(d):
    def fn_lines(path, name):
        lines = open(path).read().splitlines()
        out, on = [], False
        for ln in lines:
            if re.match(rf'^_?{name}:$', ln.strip()):
                on = True
                continue
            if on:
                if re.match(r'^(\.size|/\* end function|export|function|_?mix)', ln.strip()):
                    break
                out.append(ln)
        assert out, f"missing {name} in {path}"
        return out

    def find_off(tgt, txt, reg):
        if tgt.startswith('amd64'):
            fp = 'rsp' if tgt == 'amd64_win' else 'rbp'
            m = re.search(rf'(?:leaq\s+(-?\d*)\(%{fp}\),\s*%{reg}|movq\s+%{fp},\s*%{reg})\b', txt)
            if not m:
                return None
            return int(m.group(1)) if m.group(1) else 0
        if tgt.startswith('arm64'):
            m = re.search(rf'add\s+{reg},\s*x29,\s*#(\d+)\b', txt)
            if m:
                return int(m.group(1))
            if re.search(rf'mov\s+{reg},\s*x29\b', txt):
                return 0
            return None
        if tgt == 'rv64':
            m = re.search(rf'addi?\s+{reg},\s*fp,\s*(-?\d+)\b', txt)
            if m:
                return int(m.group(1))
            if re.search(rf'mv\s+{reg},\s*fp\b', txt):
                return 0
            return None
        return None

    # mix48_call's 2nd argument (%b8, alloc8 8) offset is 0 mod 8 on every target
    for tgt, reg in [
        ('amd64_sysv', 'rsi'), ('amd64_apple', 'rsi'), ('amd64_win', 'rdx'),
        ('arm64', 'x1'), ('arm64_apple', 'x1'), ('rv64', 'a1'),
    ]:
        txt = '\n'.join(fn_lines(os.path.join(d, f'mix_{tgt}.s'), 'mix48_call'))
        off = find_off(tgt, txt, reg)
        if off is None:
            print(f"FAIL: {tgt} mix48_call missing expected %b8 addr:\n{txt}", file=sys.stderr)
            raise SystemExit(1)
        if off % 8 != 0:
            print(f"FAIL: {tgt} mix48_call alloc8 offset {off} not 8-byte aligned", file=sys.stderr)
            raise SystemExit(1)
    # mix4816_call's 3rd argument (%c16, alloc16 16) is 0 mod 16 and 2nd (%b8) is 0 mod 8
    for tgt, r8, r16 in [
        ('amd64_sysv', 'rsi', 'rdx'), ('amd64_apple', 'rsi', 'rdx'), ('amd64_win', 'rdx', 'r8'),
        ('arm64', 'x1', 'x2'), ('arm64_apple', 'x1', 'x2'), ('rv64', 'a1', 'a2'),
    ]:
        txt = '\n'.join(fn_lines(os.path.join(d, f'mix_{tgt}.s'), 'mix4816_call'))
        o8, o16 = find_off(tgt, txt, r8), find_off(tgt, txt, r16)
        if o8 is None or o16 is None:
            print(f"FAIL: {tgt} mix4816_call missing expected addr:\n{txt}", file=sys.stderr)
            raise SystemExit(1)
        if o8 % 8 != 0 or o16 % 16 != 0:
            print(f"FAIL: {tgt} mix4816_call misaligned: b8={o8} c16={o16}", file=sys.stderr)
            raise SystemExit(1)


def rega_hint(qbe, ssa):
    for tgt, extra in [("amd64_win", []), ("amd64_win", ["--seh"]), ("amd64_sysv", []), ("arm64_apple", [])]:
        out = subprocess.check_output([qbe, *extra, "-t", tgt, ssa], text=True)
        lines = [l.strip() for l in out.splitlines() if l.strip()]
        if tgt == "amd64_win" and any(l == "endbr64" for l in lines):
            raise SystemExit(f"unexpected endbr64 in {tgt} {extra}")
        # No back-to-back reg<->reg ping-pong copies (movq %a, %b; movq %b, %a or mov xA, xB; mov xB, xA).
        for a, b in zip(lines, lines[1:]):
            m1 = re.match(r'^(movq|mov)\s+([^,\s]+),\s*([^,\s]+)$', a)
            m2 = re.match(r'^(movq|mov)\s+([^,\s]+),\s*([^,\s]+)$', b)
            if m1 and m2 and m1.group(1) == m2.group(1) and m1.group(2) == m2.group(3) and m1.group(3) == m2.group(2):
                raise SystemExit(f"ping-pong move in {tgt} {extra}: {a} / {b}")
        # Exactly 1 reg-to-reg copy of the parameter into a callee-saved register (not 4).
        if tgt.startswith("amd64"):
            movs = [l for l in lines if re.match(r'^movq\s+%\w+,\s*%\w+$', l) and "%rsp" not in l and "%rbp" not in l]
        else:
            movs = [l for l in lines if re.match(r'^mov\s+x\d+,\s*x\d+$', l)]
        if len(movs) != 1:
            raise SystemExit(f"expected 1 param save move in {tgt} {extra}, got {len(movs)}: {movs}")


SAN_ROUTES = [
    ["-t", "amd64_win"],
    ["--seh", "-t", "amd64_win"],
    ["-t", "amd64_win", "--obj"],
    ["--seh", "-t", "amd64_win", "--obj"],
    ["-t", "amd64_sysv"],
    ["-t", "amd64_sysv", "--obj"],
    ["-t", "arm64"],
    ["-t", "arm64_apple"],
]


def san_one(qbe, san_qbe, tmp_dir, env, pre_refs, item):
    i, inp, opts = item
    san_out = os.path.join(tmp_dir, f"san_{i}.out")
    ref_out = pre_refs.get((inp, tuple(opts)))
    if ref_out is None:
        ref_out = os.path.join(tmp_dir, f"ref_{i}.out")
        r1 = subprocess.run([qbe, *opts, "-o", ref_out, inp])
        if r1.returncode != 0:
            raise SystemExit(f"FAIL: p120 out/qbe {' '.join(opts)} {inp}")
    r2 = subprocess.run([san_qbe, *opts, "-o", san_out, inp], capture_output=True, text=True, env=env)
    if r2.returncode != 0:
        sys.stderr.write(r2.stderr)
        raise SystemExit(f"FAIL: p120 sanitized QBE {' '.join(opts)} {inp}")
    if r2.stderr:
        sys.stderr.write(r2.stderr)
        raise SystemExit(f"FAIL: p120 sanitized QBE {' '.join(opts)} {inp} wrote diagnostics")
    if read(ref_out) != read(san_out):
        raise SystemExit(f"FAIL: p120 sanitized QBE {' '.join(opts)} {inp}: output differs from out/qbe")


NCALLS_RE = re.compile(rb'#define P120_NCALLS ([0-9]*)')


def cases_ncalls(header):
    """`sed -n 's/^#define P120_NCALLS \\([0-9]*\\)$/\\1/p'` over cases.h, line by
    line (a CRLF line, as native Windows Python writes it, ends before its
    CR): the one definition's value; every value, newline-joined, when
    there are several (never 198 then); '' without one."""
    vals = []
    for ln in header.split(b'\n'):
        if ln.endswith(b'\r'):
            ln = ln[:-1]
        m = NCALLS_RE.fullmatch(ln)
        if m:
            vals.append(m.group(1).decode())
    return '\n'.join(vals)


SEH_PROC = re.compile(rb'^[ \t\v\f\r]*\.seh_proc ', re.M)


def usable_cpus():
    if os.environ.get('PION_E2E_GROUP_JOBS'):
        try:
            return max(1, int(os.environ['PION_E2E_GROUP_JOBS']))
        except ValueError:
            pass
    n = os.cpu_count() or 1
    if hasattr(os, 'sched_getaffinity'):
        try:
            n = min(n, len(os.sched_getaffinity(0)))
        except OSError:
            pass
    try:
        with open('/sys/fs/cgroup/cpu.max', 'r') as f:
            parts = f.readline().split()
            if len(parts) == 2 and parts[0] != 'max':
                quota, period = int(parts[0]), int(parts[1])
                if period > 0:
                    n = min(n, max(1, quota // period))
    except (OSError, ValueError):
        pass
    return max(1, n)


def static(p120_dir, tmp, qbe, pionc, root, clang, skip_seed, san_qbe, run):
    jobs = min(usable_cpus(), 4)
    pool = ThreadPoolExecutor(max_workers=jobs)
    try:
        _static(pool, jobs, p120_dir, tmp, qbe, pionc, root, clang, skip_seed, san_qbe, run)
    finally:
        # A failure leaves no queued QBE / pionc run behind (running ones finish).
        pool.shutdown(wait=True, cancel_futures=True)


def _static(pool, jobs, p120_dir, tmp, qbe, pionc, root, clang, skip_seed, san_qbe, run):
    j = lambda *a: os.path.join(tmp, *a)  # noqa: E731

    def q(args, label):
        return pool.submit(proc, [qbe, *args], label)

    F = j('fix dir')
    run_script('gen_il.py', F)
    expect = os.path.join(F, 'expect.txt')
    fixture = os.path.join(F, 'fixture.ssa')
    if read(expect).count(b'\n') != 25:
        fail('expect.txt length')
    ncalls = cases_ncalls(read(os.path.join(F, 'cases.h')))
    if ncalls != '198':
        fail(f'cases.h: {ncalls} calls, want 198')
    write(j('ncalls'), ncalls.encode() + b'\n')

    # Fixed inputs written up front for every later step.
    for name in ('mix_alloc.ssa', 'mix_drv.c'):
        shutil.copyfile(os.path.join(p120_dir, name), j(name))
    os.makedirs(j('dumpmachine', 'pkg'), exist_ok=True)
    write(j('seh_main.pion'), b'pub fn main(world : World) -> Int {\n  io_println(world, "seh")\n  0\n}\n')

    # 3. Real programs and the other backends. The 3 release benchmarks always
    # run (and give section 4 its inputs); run_e2e.sh decides whether the
    # 54 MB seed runs here (P120_SKIP_SEED, Windows PE, PION_P120_ALL).
    run_seed = skip_seed != '1'
    if run_seed:
        seed_ssa = j('seed.ssa')
        with gzip.open(os.path.join(root, 'bootstrap', 'pionc-seed.ssa.gz'), 'rb') as fin, open(seed_ssa, 'wb') as fout:
            shutil.copyfileobj(fin, fout)
        f_seed_seh = pool.submit(proc, [qbe, '--seh', '-t', 'amd64_win', '-o', j('seed.winseh.s'), seed_ssa], 'qbe --seh seed')
        f_seed = pool.submit(proc, [qbe, '-t', 'amd64_win', '-o', j('seed.win.s'), seed_ssa], 'qbe seed')

    # The QBE runs of every section and the benchmarks start now.
    f_win = q(['-t', 'amd64_win', '-o', j('win.s'), fixture], 'qbe amd64_win fixture')
    f_winseh = q(['--seh', '-t', 'amd64_win', '-o', j('winseh.s'), fixture], 'qbe --seh amd64_win fixture')
    f_dir_seh = q(['--seh', '-t', 'amd64_win', '--obj', '-o', j('winseh_dir.obj'), fixture], 'qbe direct --seh --obj fixture')
    f_dir = q(['-t', 'amd64_win', '--obj', '-o', j('win_dir.obj'), fixture], 'qbe direct --obj fixture')
    f_sysv = q(['-t', 'amd64_sysv', '-o', j('sysv.s'), fixture], 'qbe amd64_sysv fixture')
    f_mix = [q(['-t', t, '-o', j(f'mix_{t}.s'), j('mix_alloc.ssa')], f'qbe {t} mix_alloc')
             for t in ('amd64_sysv', 'amd64_apple', 'amd64_win', 'arm64', 'arm64_apple', 'rv64')]

    def bench(name):
        ssa = j(f'{name}.ssa')
        win_s = j(f'{name}.win.s')
        src = os.path.join(root, 'benchmarks', 'pion', f'{name}.pion')
        proc([pionc, 'build', '--release', '--emit-ssa', ssa, src], f'build {name}')
        proc([qbe, '-t', 'amd64_win', '-o', win_s, ssa], f'qbe {name}')
        return win_s
    f_benches = [pool.submit(bench, b) for b in ('nbody', 'spectralnorm', 'mandelbrot_mt')]

    # pionc passes --seh exactly for MSVC builds (PION_WIN_ABI=msvc)
    def abi_build(abi, out):
        r = subprocess.run([pionc, 'build', '--target', 'amd64_win', '--emit-asm', out, j('seh_main.pion')],
                           env=dict(os.environ, PION_WIN_ABI=abi))
        if r.returncode != 0:
            sys.exit(r.returncode)
    f_abi = [pool.submit(abi_build, 'msvc', j('msvc.s')), pool.submit(abi_build, 'mingw', j('mingw.s'))]
    def run_bigobj_checks():
        bigobj(qbe, j('amd64_big.ssa'), j('amd64_big.obj'))
        bigobj_section_boundary(qbe, tmp)
        addrsig_quoted_and_uleb(qbe, tmp)
    f_big = pool.submit(run_bigobj_checks)

    # 1. Structure of the amd64_win text, default (no unwind directives, what
    # MinGW builds use) and --seh (MSVC / lld-link builds): the same layout.
    f_win.result()
    f_winseh.result()
    frames([j('win.s'), expect, '--report', j('frames.txt')])
    frames([j('winseh.s'), expect, '--seh', '--report', j('frames_seh.txt')])
    if read(j('frames.txt')) != read(j('frames_seh.txt')):
        fail('--seh changed a frame')
    if not seh_minus_unwind_equals_default(j('winseh.s'), j('win.s')):
        fail('--seh text minus its .seh_* lines and COMDAT key differs from the default text')
    if b'.seh_' in read(j('win.s')):
        fail('default amd64_win text has .seh_* directives')
    if not frames_rejects([j('win.s'), expect, '--seh']):
        fail('check_frames.py --seh accepted text without unwind directives')
    if not frames_rejects([j('winseh.s'), expect]):
        fail('check_frames.py accepted .seh_* directives without --seh')
    # dynamic allocations behind 1, 3 and 5 pushed GPRs (plus %rbp) are covered
    # (awk '$1 ~ /^p120_dynpush/ && $4 == n')
    def awk_eq(field, n):
        try:
            return float(field) == n
        except ValueError:
            return field == str(n)
    rows = [ln.split() for ln in read(j('frames.txt')).decode().splitlines()]
    for n in (1, 3, 5):
        if not any(len(r) > 3 and r[0].startswith('p120_dynpush') and awk_eq(r[3], n) for r in rows):
            fail(f'no p120_dynpush function with {n} pushed GPRs')
    try:
        nmut = checker_mutants(tmp, expect)
    except SystemExit as e:
        if e.code not in (0, None):
            if isinstance(e.code, str):
                sys.stderr.write(e.code + '\n')
            fail('mutants batch')
        raise
    if nmut != 21:
        fail(f'{nmut} mutants, want 21')
    print(f'p120 check_frames: default + --seh fixture OK, {nmut} mutants rejected')

    # 2. (the runtime mutants run_e2e.sh executes on x86-64 hosts) one xmm6
    # restore of p120_leaf dropped; p120_align's frame 8 bytes off (alloc16
    # slots and %rsp misaligned: mut_misalign.s above). Linux assembles their
    # ELF form.
    if run:
        if not runtime_mutant(j('win.s'), j('mut_run.s')):
            fail('runtime mutant is not a mutant')
    if run == 'elf':
        for s in ('win.s', 'mut_run.s', 'mut_misalign.s'):
            run_script('to_elf.py', j(s), j(s + '.elf.s'))

    # 2b-direct: Direct PE/COFF emission (`qbe -t amd64_win [--seh] --obj`) needs no
    # assembler: associative COMDAT `.pdata`/`.xdata` unwind tables, none by
    # default, and BigObj above the signed 16-bit section index limit.
    f_dir_seh.result()
    if not unwind(check_unwind.check_coff, j('winseh.s'), j('winseh_dir.obj')):
        fail('direct COFF unwind tables')
    f_dir.result()
    if not unwind(check_unwind.check_no_unwind, j('win_dir.obj')):
        fail('direct default amd64_win object has unwind data')
    try:
        f_big.result()
    except (AssertionError, subprocess.CalledProcessError) as e:
        sys.stderr.write(f'{e!r}\n')
        fail('amd64_win BigObj section limits / .llvm_addrsig quoted+ULEB128')
    print('p120 direct COFF: unwind, .llvm_addrsig and 32,768/66,001-section BigObj checks OK')

    # 2c. Win64 outgoing-arg preallocation & aggregate ABI adversarial suite
    # (frames and layout here; run_e2e.sh assembles and runs it).
    adv = j('adv')
    run_script('gen_prealloc_adv.py', adv)
    a1 = q(['-t', 'amd64_win', '-o', os.path.join(adv, 'adv.s'), os.path.join(adv, 'adv.ssa')], 'qbe prealloc_adv')
    a2 = q(['--seh', '-t', 'amd64_win', '-o', os.path.join(adv, 'adv_seh.s'), os.path.join(adv, 'adv.ssa')], 'qbe --seh prealloc_adv')
    a1.result()
    a2.result()
    adv_expect = os.path.join(adv, 'adv_expect.txt')
    frames([os.path.join(adv, 'adv.s'), adv_expect, '--report', os.path.join(adv, 'frames.txt')])
    frames([os.path.join(adv, 'adv_seh.s'), adv_expect, '--seh', '--report', os.path.join(adv, 'frames_seh.txt')])
    if read(os.path.join(adv, 'frames.txt')) != read(os.path.join(adv, 'frames_seh.txt')):
        fail('prealloc_adv --seh changed a frame')
    try:
        adv_layout(os.path.join(adv, 'adv.s'))
    except (AssertionError, SystemExit, ValueError) as e:
        sys.stderr.write(f'{e}\n')
        fail('prealloc_adv assembly layout check')

    # 5. amd64_sysv saves no xmm; a function using only xmm0..xmm5 saves nothing.
    f_sysv.result()
    if b'movups' in read(j('sysv.s')):
        fail('amd64_sysv text has movups')
    with open(j('win.s'), newline='') as f:
        vol = awk_range(f.readlines(), r'^p120_vol:', r'end function')
    with open(j('vol_only.s'), 'w', newline='') as f:
        f.writelines(vol)
    frames([j('vol_only.s'), '--all-nosave'])
    # Mixed alloc4 + alloc8 (without alloc16) and alloc4 + alloc8 + alloc16 across
    # all QBE targets: slot area must be padded to the max alloc alignment so both
    # bottom-up (amd64_win) and top-down (amd64_sysv/apple rbp, arm64, rv64) keep
    # every alloc aligned.
    for f in f_mix:
        f.result()
    try:
        mix_alignment(tmp)
    except (AssertionError, SystemExit) as e:
        if str(e) not in ('', '1'):
            sys.stderr.write(f'{e}\n')
        fail('cross-target mixed alloc4+alloc8 alignment')
    # Regression: rega sethint must ignore avoided caller-saved registers in hint.m
    # (no callee<->caller ping-pong across sequential calls on amd64_win/amd64_sysv/arm64_apple)
    # and amd64_win prologues must not emit unused CET endbr64.
    try:
        rega_hint(qbe, os.path.join(p120_dir, 'rega_hint.ssa'))
    except (SystemExit, subprocess.CalledProcessError) as e:
        sys.stderr.write(f'{e}\n')
        fail('rega hint / win64 endbr64 regression')

    # 3. joined: every amd64_win function of the benchmarks and the seed passes
    # check_frames.py, and pionc's MSVC / MinGW text. Start section 4's
    # sanitized QBE replay as soon as its 4 inputs are ready so it overlaps
    # with seed check_frames and clang assembly. Run the two large seed
    # check_frames.py checks as separate OS processes (bypassing Python's GIL)
    # as soon as each qbe seed run finishes.
    f_san = []
    seed_procs = []
    try:
        f_clang = None
        bench_s = [f.result() for f in f_benches]
        if san_qbe:
            san_env = dict(os.environ,
                           ASAN_OPTIONS='detect_leaks=0:halt_on_error=1:detect_stack_use_after_return=0:fast_unwind_on_malloc=0:quarantine_size_mb=16',
                           UBSAN_OPTIONS='halt_on_error=1:print_stacktrace=1')
            pre_refs = {
                (fixture, ('-t', 'amd64_win')): j('win.s'),
                (fixture, ('--seh', '-t', 'amd64_win')): j('winseh.s'),
                (fixture, ('-t', 'amd64_win', '--obj')): j('win_dir.obj'),
                (fixture, ('--seh', '-t', 'amd64_win', '--obj')): j('winseh_dir.obj'),
                (fixture, ('-t', 'amd64_sysv')): j('sysv.s'),
                (j('nbody.ssa'), ('-t', 'amd64_win')): j('nbody.win.s'),
                (j('spectralnorm.ssa'), ('-t', 'amd64_win')): j('spectralnorm.win.s'),
                (j('mandelbrot_mt.ssa'), ('-t', 'amd64_win')): j('mandelbrot_mt.win.s'),
            }
            inputs = [fixture, j('nbody.ssa'), j('spectralnorm.ssa'), j('mandelbrot_mt.ssa')]
            tasks = [(i, inp, opts) for i, (inp, opts) in enumerate((inp, opts) for inp in inputs for opts in SAN_ROUTES)]
            assert len(tasks) == 32, f'expected 32 replay tasks, got {len(tasks)}'
            f_san = [pool.submit(san_one, qbe, san_qbe, tmp, san_env, pre_refs, t) for t in tasks]
        if run_seed:
            pending_seeds = {f_seed_seh: (j('seed.winseh.s'), True), f_seed: (j('seed.win.s'), False)}
            def spawn_seed_chk(asm_path, seh):
                cmd = [sys.executable, '-SE', os.path.join(HERE, 'check_frames.py'), asm_path, os.devnull]
                if seh:
                    cmd.append('--seh')
                return (asm_path, subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True))
            if jobs >= 2:
                while pending_seeds:
                    done_futs, _ = futures_wait(pending_seeds.keys(), return_when=FIRST_COMPLETED)
                    for df in done_futs:
                        asm_path, seh = pending_seeds.pop(df)
                        df.result()
                        if seh and clang:
                            f_clang = pool.submit(proc, [clang, '-target', 'x86_64-pc-windows-msvc', '-c', asm_path,
                                                         '-o', j('seed.winseh.obj')], 'clang assemble seed.winseh.s')
                        seed_procs.append(spawn_seed_chk(asm_path, seh))
            else:
                f_seed_seh.result()
                if clang:
                    f_clang = pool.submit(proc, [clang, '-target', 'x86_64-pc-windows-msvc', '-c', j('seed.winseh.s'),
                                                 '-o', j('seed.winseh.obj')], 'clang assemble seed.winseh.s')
                check_frames.run_args([j('seed.winseh.s'), os.devnull], True)
                f_seed.result()
                check_frames.run_args([j('seed.win.s'), os.devnull], False)
        for ws in bench_s:
            check_frames.run_args([ws, os.devnull], False)
        for asm_path, sp in seed_procs:
            out, err = sp.communicate()
            if sp.returncode != 0:
                if out:
                    sys.stderr.write(out)
                if err:
                    sys.stderr.write(err)
                fail(f'seed amd64_win check_frames failed for {os.path.basename(asm_path)}')
        seed_procs.clear()
        if f_clang is not None:
            f_clang.result()
    except check_frames.CheckError as e:
        sys.stderr.write(f'{e}\n')
        fail('benchmarks + seed amd64_win checks')
    except SystemExit as e:
        if e.code not in (0, None):
            fail('benchmarks + seed amd64_win checks')
        raise
    finally:
        for _asm_path, sp in seed_procs:
            if sp.poll() is None:
                try:
                    sp.kill()
                except OSError:
                    pass
                sp.wait()
    for f in f_abi:
        f.result()
    if not SEH_PROC.search(read(j('msvc.s'))):
        fail('pionc PION_WIN_ABI=msvc did not pass --seh')
    if b'.seh_' in read(j('mingw.s')):
        fail('pionc PION_WIN_ABI=mingw emitted .seh_*')
    frames([j('msvc.s'), os.devnull, '--seh'])
    frames([j('mingw.s'), os.devnull])

    # 4. An ASan + UBSan QBE replays every input above with output equal to out/qbe.
    if san_qbe:
        for f in f_san:
            f.result()
        print('p120 ASan+UBSan QBE: 32 outputs (4 inputs x amd64_win text/--seh/--obj/--seh+--obj / amd64_sysv text+--obj / arm64 / arm64_apple) clean and equal to out/qbe')


# ---------------------------------------------------------------------------- verify

MSG = {
    'cu_direct_seh': 'direct COFF unwind tables',
    'cu_clang_seh': 'COFF unwind tables',
    'nu_clang_def': 'default amd64_win object has unwind data',
    'cu_sehlie': 'check_unwind.py accepted a .seh_savexmm offset that differs from the store',
    'nu_gas': 'default GNU as amd64_win object has unwind data',
    'pe_seh': 'PE /OPT:REF --seh',
    'pe_def': 'PE /OPT:REF default',
    'pe_two': 'PE two-obj /OPT:REF --seh',
    'pe_seh_dir': 'PE /OPT:REF direct --seh',
    'pe_def_dir': 'PE /OPT:REF direct default',
    'pe_two_dir': 'PE two-obj direct /OPT:REF --seh',
    'cu_adv': 'prealloc_adv COFF unwind tables',
    'bad_leaf': 'runtime mutant: no xmm6 report',
    'bad_align': 'runtime mutant: no p120_align report',
    'dm_m1': 'dumpmachine: msvc --emit-asm has no .seh_proc',
    'dm_m1o': 'dumpmachine: msvc --emit-obj unwind tables',
    'dm_pkg': 'dumpmachine: msvc multi-file --emit-asm has no .seh_proc',
    'dm_g1': 'dumpmachine: gnu --emit-asm has .seh_*',
    'dm_g1o': 'dumpmachine: gnu --emit-obj has unwind data',
    'dm_pkg_g': 'dumpmachine: gnu multi-file --emit-asm has .seh_*',
    'dm_m2': 'dumpmachine: msvc --emit-asm differs after a gnu run',
    'dm_e1': 'dumpmachine: PION_WIN_ABI=msvc has no .seh_proc',
    'dm_e2': 'dumpmachine: PION_WIN_ABI=mingw has .seh_*',
}


def pe_link(args):
    pe_path, map_path = args[0], args[1]
    win_s_paths, live, dead, expect_n = [], [], [], None
    i = 2
    if i < len(args) and not args[i].startswith('--'):
        win_s_paths.append(args[i])
        i += 1
    while i < len(args):
        if args[i] == '--asm':
            win_s_paths.append(args[i + 1])
        elif args[i] == '--live':
            live = [x for x in args[i + 1].split(',') if x]
        elif args[i] == '--dead':
            dead = [x for x in args[i + 1].split(',') if x]
        elif args[i] == '--expect-entries':
            expect_n = int(args[i + 1])
        else:
            check_unwind.fail(f'unknown arg {args[i]}')
        i += 2
    if expect_n is None:
        expect_n = sum(int(s.split(':', 1)[1]) if ':' in s else 1 for s in live)
    check_unwind.check_pe_link(pe_path, map_path, win_s_paths, live, dead, expect_n)


def verify(argv):
    i = 0
    while i < len(argv):
        op = argv[i]
        if op == 'coff':
            s, obj, key = argv[i + 1:i + 4]
            i += 4
            ok = unwind(check_unwind.check_coff, s, obj)
        elif op == 'coff_lie':
            s, obj, key = argv[i + 1:i + 4]
            i += 4
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                accepted = unwind(check_unwind.check_coff, s, obj)
            if accepted:
                fail(MSG[key])
            # its own diagnostic, not a crash
            ok = re.search(r'^FAIL: check_unwind', buf.getvalue(), re.M) is not None
            if not ok:
                sys.stderr.write(buf.getvalue())
                fail('sehlie: no unwind diagnostic')
        elif op == 'nounwind':
            obj, key = argv[i + 1:i + 3]
            i += 3
            ok = unwind(check_unwind.check_no_unwind, obj)
        elif op == 'pelink':
            key, n = argv[i + 1], int(argv[i + 2])
            args = argv[i + 3:i + 3 + n]
            i += 3 + n
            ok = unwind(pe_link, args)
        elif op == 'grep':
            path, rx, key = argv[i + 1:i + 4]
            i += 4
            ok = re.search(rx.encode(), read(path), re.M) is not None
            if not ok:
                sys.stderr.write(read(path).decode('utf-8', 'replace'))
        elif op == 'nogrep':
            path, text, key = argv[i + 1:i + 4]
            i += 4
            ok = text.encode() not in read(path)
        elif op == 'same':
            a, b, key = argv[i + 1:i + 4]
            i += 4
            ok = read(a) == read(b)
        else:
            fail(f'verify: unknown check {op!r}')
        if not ok:
            fail(MSG[key])


def main():
    if len(sys.argv) > 1 and sys.argv[1] == 'static' and len(sys.argv) == 11:
        static(*sys.argv[2:11])
    elif len(sys.argv) > 1 and sys.argv[1] == 'verify':
        verify(sys.argv[2:])
    else:
        sys.exit(__doc__)


if __name__ == '__main__':
    main()
