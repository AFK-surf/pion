"""P128 structural checks (ELF64 / Mach-O objects and Wasm32 modules).

  check.py elf <obj.o>        -- `.shstrtab` suffix sharing and section symbols
                                 for private literals (QBE amd64 ELF writer)
  check.py objcmp <a.o> <b.o> -- a direct and a GAS/Clang object agree (auto-
                                 detects ELF64 x86_64 and Mach-O arm64):
                                 non-`.text` allocated sections match with the
                                 same relocation targets, and every `.text`
                                 function matches instruction-by-instruction
                                 after normalizing only encoder/relocation
                                 representation details
  check.py tamper <in.o> <out.o>
                              -- mutate 1 real `.text` instruction in <in.o>
                                 into a different valid instruction (negative
                                 self-test for `objcmp`)
  check.py litsym <o> section|named
                              -- `pion_cstr_0` via its section symbol (S + A
                                 only) or by name (also loaded via the GOT)
  check.py wasm <mod.wasm>    -- no `__pion_map_hash`, no unreferenced function
"""
import re
import shutil
import struct
import subprocess
import sys


def fail(msg):
    print('FAIL: p128 check.py: ' + msg, file=sys.stderr)
    sys.exit(1)


def cstr(tab, off):
    end = tab.find(b'\0', off)
    if end < 0:
        fail('unterminated string at %d' % off)
    return tab[off:end]


# ---------------------------------------------------------------- ELF64 ----

SHT_RELA, SHT_NOBITS, SHT_SYMTAB = 4, 8, 2
SHF_ALLOC = 2
STT_OBJECT, STT_SECTION = 1, 3
LITERAL = re.compile(rb'pion_str_[0-9]+_hdr|pion_cstr_[0-9]+')


def elf(data, what):
    if len(data) < 64 or data[:4] != b'\x7fELF' or data[4] != 2 or data[5] != 1:
        fail('%s is not a little-endian ELF64 file' % what)
    shoff = struct.unpack_from('<Q', data, 0x28)[0]
    shentsize, shnum, shstrndx = struct.unpack_from('<HHH', data, 0x3A)
    if shentsize != 64 or shnum == 0:
        fail('%s: bad section header table' % what)
    secs = []
    for i in range(shnum):
        (name, typ, flags, addr, off, size, link, info, align,
         entsize) = struct.unpack_from('<IIQQQQIIQQ', data, shoff + i * 64)
        secs.append(dict(name_off=name, type=typ, flags=flags, off=off, size=size,
                         link=link, info=info, entsize=entsize))
    sh = secs[shstrndx]
    shstr = data[sh['off']:sh['off'] + sh['size']]
    for s in secs:
        s['name'] = cstr(shstr, s['name_off'])
        s['data'] = b'' if s['type'] == SHT_NOBITS else data[s['off']:s['off'] + s['size']]
    return secs, shstr


def check_elf(path):
    data = open(path, 'rb').read()
    secs, shstr = elf(data, path)
    rela = [s for s in secs if s['type'] == SHT_RELA]
    if not rela:
        fail('%s has no relocation sections' % path)
    for r in rela:
        target = secs[r['info']]
        if r['name'] != b'.rela' + target['name']:
            fail('%s: %r relocates %r' % (path, r['name'], target['name']))
        # The target's name is the tail of `.rela<name>` in `.shstrtab`.
        if target['name_off'] != r['name_off'] + 5:
            fail('%s: %r at %d is not the suffix of %r at %d' % (
                path, target['name'], target['name_off'], r['name'], r['name_off']))
    if shstr.count(b'.rela') != len(rela):
        fail('%s: .shstrtab holds %d `.rela` names for %d RELA sections'
             % (path, shstr.count(b'.rela'), len(rela)))
    names = [s['name'] for s in secs[1:]]
    if len(set(names)) != len(names):
        fail('%s: duplicate section names %r' % (path, names))
    # Every name is stored once: nothing in `.shstrtab` but the (shared) names.
    if len(shstr) != 1 + sum(len(n) + 1 for n in names if not any(
            r['name'] == b'.rela' + n for r in rela)):
        fail('%s: .shstrtab is %d bytes, names need fewer' % (path, len(shstr)))

    symtab = [s for s in secs if s['type'] == SHT_SYMTAB]
    if len(symtab) != 1:
        fail('%s: %d symbol tables' % (path, len(symtab)))
    st = symtab[0]
    strtab = secs[st['link']]['data']
    syms = []
    for i in range(st['size'] // 24):
        name, info, other, shndx, value, size = struct.unpack_from('<IBBHQQ', st['data'], i * 24)
        syms.append((cstr(strtab, name), info >> 4, info & 15, shndx, value, size))
    named = [s for s in syms if LITERAL.fullmatch(s[0])]
    if named:
        fail('%s: private literals still have named symbols: %r' % (path, named[:4]))
    if LITERAL.search(strtab):
        fail('%s: .strtab still spells a private literal name' % path)
    lit_secs = {}
    for i, s in enumerate(secs):
        m = re.fullmatch(rb'\.(?:ro)?data\.(pion_str_[0-9]+_hdr|pion_cstr_[0-9]+)', s['name'])
        if m:
            lit_secs[i] = m.group(1)
    kinds = {k[:9] for k in lit_secs.values()}
    if kinds != {b'pion_str_', b'pion_cstr'}:
        fail('%s: want both literal kinds, found sections %r' % (path, sorted(lit_secs.values())))
    sec_syms = {s[3]: idx for idx, s in enumerate(syms) if s[2] == STT_SECTION}
    used = set()
    for r in rela:
        for i in range(r['size'] // 24):
            _, info, _ = struct.unpack_from('<QQq', r['data'], i * 24)
            used.add(info >> 32)
    for i in lit_secs:
        idx = sec_syms.get(i)
        if idx is None or syms[idx][1] != 0 or syms[idx][4] != 0:
            fail('%s: literal section %r has no local section symbol' % (path, secs[i]['name']))
        if idx not in used:
            fail('%s: literal section %r is never relocated against' % (path, secs[i]['name']))
    print('p128 elf %s: %d RELA names shared, %d literal sections via STT_SECTION, '
          '0 named literal symbols' % (path.rsplit('/', 1)[-1], len(rela), len(lit_secs)))


def relocs(path):
    """Allocated sections and their relocations with symbolic targets:
    (section, offset) for local definitions, the name for anything else."""
    secs, _ = elf(open(path, 'rb').read(), path)
    st = [s for s in secs if s['type'] == SHT_SYMTAB][0]
    strtab = secs[st['link']]['data']
    syms = []
    for i in range(st['size'] // 24):
        name, info, other, shndx, value, size = struct.unpack_from('<IBBHQQ', st['data'], i * 24)
        bind, typ = info >> 4, info & 15
        if typ == STT_SECTION:
            syms.append((secs[shndx]['name'], 0))
        elif bind == 0 and 0 < shndx < len(secs):
            syms.append((secs[shndx]['name'], value))
        else:
            syms.append((cstr(strtab, name), 0))
    out = {}
    for s in secs:
        if s['flags'] & SHF_ALLOC and s['name'] != b'.note.GNU-stack':
            out[s['name']] = [s['type'], s['flags'], s['size'], s['data'], []]
    for r in secs:
        if r['type'] != SHT_RELA:
            continue
        target = secs[r['info']]['name']
        for i in range(r['size'] // 24):
            off, info, addend = struct.unpack_from('<QQq', r['data'], i * 24)
            sec, value = syms[info >> 32]
            out[target][4].append((off, info & 0xFFFFFFFF, sec, value + addend))
    return out


def find_objdump():
    for name in ('objdump', 'llvm-objdump'):
        p = shutil.which(name)
        if p:
            return p
    fail('neither objdump nor llvm-objdump found on PATH')


def run_objdump(path, extra_args=()):
    tool = find_objdump()
    cmd = [tool, '-d', '-r'] + list(extra_args) + [path]
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if p.returncode != 0:
        fail('%s failed on %s: %s' % (' '.join(cmd), path, p.stderr.strip()))
    return p.stdout


X86_PC_REL_TYPES = {2, 4, 9, 22, 41, 42}
X86_GOT_REL_TYPES = {9, 41, 42}
X86_MNEMONIC_ALIASES = {
    'jmpq': 'jmp',
    'callq': 'call',
    'retq': 'ret',
    'leaveq': 'leave',
    'cltd': 'cdq',
    'cqto': 'cqo',
    'cwtl': 'cwde',
}
X86_BRANCH_RE = re.compile(r'^(?:jmp|call|j[a-z]{1,3})$')
X86_PADDING_RE = re.compile(
    r'^(?:(?:cs|ds|es|fs|gs|ss|data16)\s+)*(?:nop[wlq]?|int3)(?:\s+.*)?$'
)
X86_INSN_LINE_RE = re.compile(r'^\s*([0-9a-fA-F]+):\s+(.*)$')
X86_SEC_HDR_RE = re.compile(r'^Disassembly of section ([^:]+):')
X86_TARGET_ADDR_RE = re.compile(r'^([0-9a-fA-F]+)(?:\s+<[^>]*>)?$')
X86_RIP_DISP_RE = re.compile(r'(?:-?0x[0-9a-fA-F]+|-?[0-9]+)\(%rip\)')


def parse_elf_text_disasm(path):
    """Parse `objdump -d -r --no-show-raw-insn` into {sec_name_bytes: [(addr, insn_str), ...]}."""
    out = run_objdump(path, ('--no-show-raw-insn',))
    funcs = {}
    cur = None
    for line in out.splitlines():
        m = X86_SEC_HDR_RE.match(line)
        if m:
            sec = m.group(1).strip().encode()
            cur = sec if sec.startswith(b'.text') else None
            if cur is not None:
                funcs.setdefault(cur, [])
            continue
        if cur is None:
            continue
        # Skip relocation lines (indented with extra tabs/spaces and containing R_X86_64_)
        if 'R_X86_64_' in line or line.startswith('\t\t'):
            continue
        m = X86_INSN_LINE_RE.match(line)
        if not m:
            continue
        addr = int(m.group(1), 16)
        body = m.group(2).strip()
        if not body:
            continue
        # Strip trailing `# ...` objdump comments
        hash_idx = body.find('#')
        if hash_idx >= 0:
            body = body[:hash_idx].strip()
        body = ' '.join(body.split())
        if body:
            funcs[cur].append((addr, body))
    return funcs


def normalize_elf_text_fn(sec_name, sec_size, insns, sec_relocs):
    """Normalize one ELF64 x86_64 `.text*` function to [(norm_insn, norm_relocs), ...]."""
    # Strip trailing padding (`nop` / `int3`) only at function end.
    trimmed = list(insns)
    while trimmed and X86_PADDING_RE.match(trimmed[-1][1]):
        trimmed.pop()
    addr_to_idx = {addr: i for i, (addr, _) in enumerate(trimmed)}
    if trimmed:
        # Map first stripped trailing pad address (if any) and section end to len(trimmed).
        if len(trimmed) < len(insns):
            addr_to_idx[insns[len(trimmed)][0]] = len(trimmed)
        addr_to_idx[sec_size] = len(trimmed)

    rel_sorted = sorted(sec_relocs, key=lambda r: r[0])
    ri = 0
    out = []
    for i, (addr, body) in enumerate(trimmed):
        next_addr = trimmed[i + 1][0] if i + 1 < len(trimmed) else (
            insns[len(trimmed)][0] if len(trimmed) < len(insns) else sec_size
        )
        # Collect relocations belonging to [addr, next_addr)
        norm_rels = []
        while ri < len(rel_sorted) and rel_sorted[ri][0] < addr:
            ri += 1
        while ri < len(rel_sorted) and rel_sorted[ri][0] < next_addr:
            off, rtype, target, val = rel_sorted[ri]
            ri += 1
            eff_val = val + (next_addr - off) if rtype in X86_PC_REL_TYPES else val
            if rtype in (2, 4) and isinstance(target, bytes) and target.startswith(b'.text'):
                rtype_key = 'PC32/PLT32'
            elif rtype in X86_GOT_REL_TYPES:
                rtype_key = 'GOTPCREL'
            else:
                rtype_key = rtype
            norm_rels.append((rtype_key, target, eff_val))

        parts = body.split(' ', 1)
        op = X86_MNEMONIC_ALIASES.get(parts[0], parts[0])
        rest = parts[1] if len(parts) > 1 else ''

        if norm_rels:
            if X86_BRANCH_RE.match(op) and rest and X86_TARGET_ADDR_RE.match(rest):
                rest = '<RELOC>'
            else:
                rest = X86_RIP_DISP_RE.sub('0x0(%rip)', rest)
        elif X86_BRANCH_RE.match(op) and rest:
            tm = X86_TARGET_ADDR_RE.match(rest)
            if tm:
                taddr = int(tm.group(1), 16)
                if taddr in addr_to_idx:
                    rest = '@insn%d' % addr_to_idx[taddr]

        norm_insn = ('%s %s' % (op, rest)).strip()
        out.append((norm_insn, tuple(norm_rels)))
    return out


def format_norm_item(item):
    insn, rels = item
    if not rels:
        return insn
    rtxt = ', '.join(
        '%s:%s%+d' % (rt, tgt.decode('utf-8', 'replace') if isinstance(tgt, bytes) else tgt, val)
        for rt, tgt, val in rels
    )
    return '%s  [%s]' % (insn, rtxt)


def compare_norm_funcs(funcs_a, funcs_b, path_a, path_b):
    """Compare {fn_name: [(norm_insn, norm_relocs), ...]} strictly and return total insn count."""
    keys_a = sorted(funcs_a.keys())
    keys_b = sorted(funcs_b.keys())
    if keys_a != keys_b:
        fail('.text functions differ between %s and %s: %r vs %r' % (path_a, path_b, keys_a, keys_b))
    total_insns = 0
    for fn in keys_a:
        la, lb = funcs_a[fn], funcs_b[fn]
        fn_str = fn.decode('utf-8', 'replace') if isinstance(fn, bytes) else fn
        if len(la) != len(lb):
            # Find first differing index for actionable diagnostics
            nmin = min(len(la), len(lb))
            diff_idx = nmin
            for i in range(nmin):
                if la[i] != lb[i]:
                    diff_idx = i
                    break
            sa = format_norm_item(la[diff_idx]) if diff_idx < len(la) else '<end>'
            sb = format_norm_item(lb[diff_idx]) if diff_idx < len(lb) else '<end>'
            fail('.text instruction mismatch in %s: length %d vs %d (first diff at #%d: %r vs %r)' % (
                fn_str, len(la), len(lb), diff_idx, sa, sb))
        for i, (ia, ib) in enumerate(zip(la, lb)):
            if ia != ib:
                ctx_lo = max(0, i - 2)
                ctx_hi = min(len(la), i + 3)
                lines = [
                    '.text instruction mismatch in %s at insn #%d:' % (fn_str, i),
                    '  %s: %s' % (path_a, format_norm_item(ia)),
                    '  %s: %s' % (path_b, format_norm_item(ib)),
                    '  context (%s):' % path_a,
                ]
                for k in range(ctx_lo, ctx_hi):
                    mark = '>>' if k == i else '  '
                    lines.append('    %s #%d: %s' % (mark, k, format_norm_item(la[k])))
                lines.append('  context (%s):' % path_b)
                for k in range(ctx_lo, ctx_hi):
                    mark = '>>' if k == i else '  '
                    lines.append('    %s #%d: %s' % (mark, k, format_norm_item(lb[k])))
                fail('\n'.join(lines))
        total_insns += len(la)
    if total_insns == 0:
        fail('%s: .text has 0 instructions' % path_a)
    return total_insns


def check_objcmp_elf(a, b):
    ra, rb = relocs(a), relocs(b)
    lit = re.compile(rb'\.(?:ro)?data\.(pion_str_[0-9]+_hdr|pion_cstr_[0-9]+)')
    lits = [n for n in ra if lit.fullmatch(n)]
    if len(lits) < 2:
        fail('%s has %d literal sections' % (a, len(lits)))
    names_a = sorted(n for n, v in ra.items() if v[2] or v[4])
    names_b = sorted(n for n, v in rb.items() if v[2] or v[4])
    if names_a != names_b:
        fail('allocated sections differ: %r vs %r' % (names_a, names_b))
    nrefs = 0
    for n in names_a:
        va, vb = ra[n], rb[n]
        if not n.startswith(b'.text'):
            if va[:4] != vb[:4] or sorted(va[4]) != sorted(vb[4]):
                fail('section %r differs between %s and %s' % (n, a, b))
            continue
        seq_a = [(t, sec, val) for _, t, sec, val in sorted(va[4]) if lit.fullmatch(sec)]
        seq_b = [(t, sec, val) for _, t, sec, val in sorted(vb[4]) if lit.fullmatch(sec)]
        if seq_a != seq_b:
            fail('%r: literal references differ: %r vs %r' % (n, seq_a[:6], seq_b[:6]))
        nrefs += len(seq_a)
    if nrefs == 0:
        fail('%s: .text never refers to a literal' % a)

    dis_a = parse_elf_text_disasm(a)
    dis_b = parse_elf_text_disasm(b)
    text_secs = [n for n in names_a if n.startswith(b'.text')]
    norm_a, norm_b = {}, {}
    for n in text_secs:
        if n not in dis_a or n not in dis_b:
            fail('missing disassembly for %r' % n)
        norm_a[n] = normalize_elf_text_fn(n, ra[n][2], dis_a[n], ra[n][4])
        norm_b[n] = normalize_elf_text_fn(n, rb[n][2], dis_b[n], rb[n][4])
    total_insns = compare_norm_funcs(norm_a, norm_b, a, b)
    print('p128 objcmp (ELF64): %d sections, %d literal sections identical; '
          '%d .text functions (%d insns) match instruction-by-instruction, %d literal refs' % (
              len(names_a), len(lits), len(text_secs), total_insns, nrefs))


# --------------------------------------------------------------- Mach-O ----

MH_MAGIC_64 = 0xFEEDFACF
CPU_TYPE_ARM64 = 0x0100000C
LC_SYMTAB = 0x02
LC_SEGMENT_64 = 0x19
N_TYPE_MASK = 0x0E
N_SECT = 0x0E
N_EXT = 0x01
ARM64_RELOC_ADDEND = 10

ARM64_INSN_LINE_RE = re.compile(r'^\s*([0-9a-fA-F]+):\s+(.*)$')
ARM64_BRANCH_RE = re.compile(r'^(?:b|bl|b\.[a-z]{2}|cbz|cbnz|tbz|tbnz)$')
ARM64_BRANCH_TGT_RE = re.compile(r'(0x[0-9a-fA-F]+)(?:\s+<[^>]*>)?$')


def parse_macho64(path):
    data = open(path, 'rb').read()
    if len(data) < 32:
        fail('%s is too small for Mach-O 64-bit' % path)
    magic, cputype, cpusub, filetype, ncmds, sizeofcmds, flags, _ = struct.unpack_from('<8I', data, 0)
    if magic != MH_MAGIC_64:
        fail('%s is not a little-endian Mach-O 64-bit file' % path)
    if cputype != CPU_TYPE_ARM64:
        fail('%s is not an ARM64 Mach-O object (cputype=0x%x)' % (path, cputype))

    sects = []
    symtab_info = None
    off = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from('<II', data, off)
        if cmd == LC_SEGMENT_64:
            nsects = struct.unpack_from('<I', data, off + 64)[0]
            soff = off + 72
            for _ in range(nsects):
                sectname = data[soff:soff + 16].split(b'\0', 1)[0]
                segname = data[soff + 16:soff + 32].split(b'\0', 1)[0]
                addr, size, foff, align, reloff, nreloc, sflags = struct.unpack_from('<QQIIIII', data, soff + 32)
                sdata = b'' if foff == 0 else data[foff:foff + size]
                raw_rels = []
                for j in range(nreloc):
                    r_addr, r_info = struct.unpack_from('<iI', data, reloff + j * 8)
                    raw_rels.append((r_addr, r_info))
                sects.append(dict(
                    segname=segname, sectname=sectname, addr=addr, size=size,
                    offset=foff, align=align, reloff=reloff, nreloc=nreloc,
                    flags=sflags, data=sdata, raw_relocs=raw_rels,
                ))
                soff += 80
        elif cmd == LC_SYMTAB:
            symoff, nsyms, stroff, strsize = struct.unpack_from('<4I', data, off + 8)
            symtab_info = (symoff, nsyms, stroff, strsize)
        off += cmdsize

    if symtab_info is None:
        fail('%s: missing LC_SYMTAB' % path)
    symoff, nsyms, stroff, strsize = symtab_info
    strtab = data[stroff:stroff + strsize]
    syms = []
    for i in range(nsyms):
        n_strx, n_type, n_sect, n_desc, n_value = struct.unpack_from('<IBBHQ', data, symoff + i * 16)
        name = cstr(strtab, n_strx)
        syms.append((name, n_type, n_sect, n_desc, n_value))
    return data, sects, syms


def macho_resolve_relocs(sects, syms, raw_relocs):
    """Resolve Mach-O ARM64 relocations into {addr: [(rtype, target, offset), ...]}."""
    def resolve_sym(idx):
        name, n_type, n_sect, _, n_value = syms[idx]
        if (n_type & N_TYPE_MASK) == N_SECT and 1 <= n_sect <= len(sects):
            sec = sects[n_sect - 1]
            sec_key = sec['segname'] + b',' + sec['sectname']
            # Map local symbols (including `l.p.*` / `_pion_str_*` / `ltmp*`) to (section, offset).
            if not (n_type & N_EXT) or sec['sectname'] != b'__text':
                return (sec_key, n_value - sec['addr'])
            return (name, 0)
        return (name, 0)

    by_addr = {}
    pending_addend = {}
    # First pass: collect ARM64_RELOC_ADDEND per address (Mach-O stores relocs in reverse order
    # or paired at the same r_address).
    non_addend = []
    for r_addr, r_info in raw_relocs:
        r_sym = r_info & 0x00FFFFFF
        r_extern = (r_info >> 27) & 1
        r_type = (r_info >> 28) & 0xF
        if r_type == ARM64_RELOC_ADDEND:
            addend = r_sym - (1 << 24) if (r_sym & 0x800000) else r_sym
            pending_addend[r_addr] = addend
        else:
            non_addend.append((r_addr, r_type, r_extern, r_sym))
    for r_addr, r_type, r_extern, r_sym in non_addend:
        if r_extern:
            target, base_off = resolve_sym(r_sym)
        else:
            sec = sects[r_sym - 1]
            target, base_off = (sec['segname'] + b',' + sec['sectname'], 0)
        addend = pending_addend.get(r_addr, 0)
        by_addr.setdefault(r_addr, []).append((r_type, target, base_off + addend))
    for k in by_addr:
        by_addr[k].sort()
    return by_addr


def parse_macho_text_disasm(path):
    """Parse `objdump -d -r --no-show-raw-insn` of Mach-O `__TEXT,__text` -> [(addr, insn_str), ...]."""
    out = run_objdump(path, ('--no-show-raw-insn',))
    insns = []
    in_text = False
    for line in out.splitlines():
        if line.startswith('Disassembly of section '):
            in_text = '__TEXT,__text' in line
            continue
        if not in_text:
            continue
        if 'ARM64_RELOC_' in line or line.startswith('\t\t'):
            continue
        m = ARM64_INSN_LINE_RE.match(line)
        if not m:
            continue
        addr = int(m.group(1), 16)
        body = m.group(2).strip()
        if not body:
            continue
        # Strip Apple LLVM objdump `; =imm` comment
        semi = body.find(';')
        if semi >= 0:
            body = body[:semi].strip()
        body = ' '.join(body.split())
        if body:
            insns.append((addr, body))
    return insns


def macho_text_functions(sects, syms, insns, text_relocs):
    """Split `__TEXT,__text` instructions by real function symbols and normalize each function."""
    text_idx = None
    for i, s in enumerate(sects):
        if s['segname'] == b'__TEXT' and s['sectname'] == b'__text':
            text_idx = i + 1
            text_sec = s
            break
    if text_idx is None:
        fail('Mach-O object has no __TEXT,__text section')

    # Collect non-temp symbols in __TEXT,__text sorted by address.
    fn_starts = {}
    for name, n_type, n_sect, _, n_value in syms:
        if (n_type & N_TYPE_MASK) == N_SECT and n_sect == text_idx:
            if name.startswith(b'ltmp') or name.startswith(b'L'):
                continue
            off = n_value - text_sec['addr']
            # Prefer external symbol name if two share an address.
            if off not in fn_starts or (n_type & N_EXT):
                fn_starts[off] = name
    if not fn_starts:
        fail('Mach-O __TEXT,__text has no function symbols')

    ordered = sorted(fn_starts.items())
    out = {}
    for fi, (start_off, fn_name) in enumerate(ordered):
        end_off = ordered[fi + 1][0] if fi + 1 < len(ordered) else text_sec['size']
        fn_insns = [(a - text_sec['addr'], body) for a, body in insns
                    if start_off <= (a - text_sec['addr']) < end_off]
        while fn_insns and fn_insns[-1][1] == 'nop':
            fn_insns.pop()
        addr_to_idx = {a: i for i, (a, _) in enumerate(fn_insns)}
        addr_to_idx[end_off] = len(fn_insns)

        norm_list = []
        for a, body in fn_insns:
            rels = tuple(text_relocs.get(a, ()))
            parts = body.split(' ', 1)
            op = parts[0]
            rest = parts[1] if len(parts) > 1 else ''
            if rels:
                if op == 'adrp':
                    # `adrp x1, 0x0 <_pion_fn_area>` -> `adrp x1, <RELOC>`
                    comma = rest.find(',')
                    if comma >= 0:
                        rest = rest[:comma + 1] + ' <RELOC>'
                elif ARM64_BRANCH_RE.match(op):
                    rest = ARM64_BRANCH_TGT_RE.sub('<RELOC>', rest)
            elif ARM64_BRANCH_RE.match(op) and rest:
                m = ARM64_BRANCH_TGT_RE.search(rest)
                if m:
                    taddr = int(m.group(1), 16) - text_sec['addr']
                    if taddr in addr_to_idx:
                        rest = rest[:m.start()] + ('@insn%d' % addr_to_idx[taddr])
            norm_insn = ('%s %s' % (op, rest)).strip()
            norm_list.append((norm_insn, rels))
        out[fn_name] = norm_list
    return out


def check_objcmp_macho(a, b):
    _, sects_a, syms_a = parse_macho64(a)
    _, sects_b, syms_b = parse_macho64(b)

    # Compare non-__text data/const/cstring sections byte-for-byte + relocations.
    def data_secs(sects, syms):
        out = {}
        for s in sects:
            if s['segname'] == b'__TEXT' and s['sectname'] == b'__text':
                continue
            if s['sectname'] in (b'__compact_unwind', b'__eh_frame'):
                continue
            key = s['segname'] + b',' + s['sectname']
            rels = macho_resolve_relocs(sects, syms, s['raw_relocs'])
            out[key] = (s['size'], s['data'], sorted(rels.items()))
        return out

    da, db = data_secs(sects_a, syms_a), data_secs(sects_b, syms_b)
    if sorted(da.keys()) != sorted(db.keys()):
        fail('Mach-O data sections differ: %r vs %r' % (sorted(da.keys()), sorted(db.keys())))
    for k in sorted(da.keys()):
        if da[k] != db[k]:
            fail('Mach-O section %r differs between %s and %s (size %d vs %d)' % (
                k, a, b, da[k][0], db[k][0]))

    text_a = [s for s in sects_a if s['segname'] == b'__TEXT' and s['sectname'] == b'__text'][0]
    text_b = [s for s in sects_b if s['segname'] == b'__TEXT' and s['sectname'] == b'__text'][0]
    rels_a = macho_resolve_relocs(sects_a, syms_a, text_a['raw_relocs'])
    rels_b = macho_resolve_relocs(sects_b, syms_b, text_b['raw_relocs'])
    dis_a = parse_macho_text_disasm(a)
    dis_b = parse_macho_text_disasm(b)
    funcs_a = macho_text_functions(sects_a, syms_a, dis_a, rels_a)
    funcs_b = macho_text_functions(sects_b, syms_b, dis_b, rels_b)
    total_insns = compare_norm_funcs(funcs_a, funcs_b, a, b)
    print('p128 objcmp (Mach-O arm64): %d data sections identical; '
          '%d __text functions (%d insns) match instruction-by-instruction' % (
              len(da), len(funcs_a), total_insns))


def check_objcmp(a, b):
    ma = open(a, 'rb').read(4)
    mb = open(b, 'rb').read(4)
    if ma != mb:
        fail('object format mismatch: %r vs %r' % (ma, mb))
    if ma == b'\x7fELF':
        check_objcmp_elf(a, b)
    elif ma == struct.pack('<I', MH_MAGIC_64):
        check_objcmp_macho(a, b)
    else:
        fail('unsupported object magic %r in %s' % (ma, a))


# ----------------------------------------------------------- Tamper test ---

def tamper_elf(src, dst):
    data = bytearray(open(src, 'rb').read())
    secs, _ = elf(bytes(data), src)
    rel_offs = {}
    for r in secs:
        if r['type'] == SHT_RELA:
            tname = secs[r['info']]['name']
            s = rel_offs.setdefault(tname, set())
            for i in range(r['size'] // 24):
                off, _, _ = struct.unpack_from('<QQq', r['data'], i * 24)
                s.add(off)

    # Disassemble with raw bytes to pick a safe 1-byte mutation producing a valid distinct insn.
    out = run_objdump(src)
    cur = None
    sec_by_name = {s['name']: s for s in secs}
    # Safe 1-byte opcodes/registers to mutate: e.g. `55` (push %rbp) -> `53` (push %rbx),
    # or `c3`? No, never break control flow/length; mutate single-byte push/pop or 1-byte imm/reg.
    candidates = []
    for line in out.splitlines():
        m = X86_SEC_HDR_RE.match(line)
        if m:
            sec = m.group(1).strip().encode()
            cur = sec if sec.startswith(b'.text') else None
            continue
        if cur is None or 'R_X86_64_' in line or line.startswith('\t\t'):
            continue
        m = re.match(r'^\s*([0-9a-fA-F]+):\s+((?:[0-9a-fA-F]{2}\s+)+)\s*(.+)$', line)
        if not m:
            continue
        addr = int(m.group(1), 16)
        raw = [int(x, 16) for x in m.group(2).split()]
        insn = ' '.join(m.group(3).split())
        if any(addr <= ro < addr + len(raw) for ro in rel_offs.get(cur, ())):
            continue
        if len(raw) == 1 and raw[0] == 0x55:  # push %rbp -> push %rbx (0x53)
            candidates.append((cur, addr, 0, 0x53, insn))
        elif len(raw) >= 3 and raw[0] == 0x48 and raw[1] == 0x83 and raw[2] == 0xEC:  # sub $imm8, %rsp
            candidates.append((cur, addr, 3, raw[3] ^ 0x10, insn))
        elif len(raw) == 2 and raw[0] == 0x31 and raw[1] == 0xC0:  # xor %eax,%eax -> xor %ecx,%ecx (0xC9)
            candidates.append((cur, addr, 1, 0xC9, insn))

    if not candidates:
        fail('tamper_elf: could not find a safe x86_64 instruction to mutate in %s' % src)
    sec_name, addr, byte_idx, new_byte, orig_insn = candidates[0]
    file_off = sec_by_name[sec_name]['off'] + addr + byte_idx
    old_byte = data[file_off]
    data[file_off] = new_byte
    open(dst, 'wb').write(data)
    # Verify mutated object still disassembles cleanly without `(bad)`.
    dis = run_objdump(dst, ('--no-show-raw-insn',))
    if '(bad)' in dis:
        fail('tamper_elf: mutation produced invalid instruction in %s' % dst)
    print('p128 tamper (ELF64): %s+0x%x byte 0x%02x -> 0x%02x (was `%s`)' % (
        sec_name.decode(), addr + byte_idx, old_byte, new_byte, orig_insn))


def tamper_macho(src, dst):
    raw_bytes, sects, _ = parse_macho64(src)
    data = bytearray(raw_bytes)
    text_sec = [s for s in sects if s['segname'] == b'__TEXT' and s['sectname'] == b'__text'][0]
    rel_addrs = {r_addr for r_addr, _ in text_sec['raw_relocs']}
    dis = parse_macho_text_disasm(src)
    chosen = None
    for addr, body in dis:
        off = addr - text_sec['addr']
        if off in rel_addrs:
            continue
        op = body.split(' ', 1)[0]
        if op in ('nop', 'ret') or ARM64_BRANCH_RE.match(op):
            continue
        chosen = (off, body)
        break
    if chosen is None:
        fail('tamper_macho: could not find a safe ARM64 instruction to mutate in %s' % src)
    off, orig_insn = chosen
    file_off = text_sec['offset'] + off
    old_word = struct.unpack_from('<I', data, file_off)[0]
    # Flip bit 0 (lowest bit of Rd/Rt): always a valid distinct ARM64 register encoding.
    new_word = old_word ^ 0x1
    struct.pack_into('<I', data, file_off, new_word)
    open(dst, 'wb').write(data)
    dis2 = run_objdump(dst, ('--no-show-raw-insn',))
    if '<unknown>' in dis2 or '.long' in dis2:
        fail('tamper_macho: mutation produced invalid instruction in %s' % dst)
    print('p128 tamper (Mach-O arm64): __text+0x%x word 0x%08x -> 0x%08x (was `%s`)' % (
        off, old_word, new_word, orig_insn))


def cmd_tamper(src, dst):
    magic = open(src, 'rb').read(4)
    if magic == b'\x7fELF':
        tamper_elf(src, dst)
    elif magic == struct.pack('<I', MH_MAGIC_64):
        tamper_macho(src, dst)
    else:
        fail('tamper: unsupported object magic %r in %s' % (magic, src))


R_X86_64_GOTPCREL = 9


def check_litsym(path, want):
    """How `pion_cstr_0` is referenced: `section` (local STT_SECTION symbol,
    no name) or `named` (a local STT_OBJECT `pion_cstr_0` at offset 0, used by
    a GOTPCREL relocation)."""
    data = open(path, 'rb').read()
    secs, _ = elf(data, path)
    st = [s for s in secs if s['type'] == SHT_SYMTAB][0]
    strtab = secs[st['link']]['data']
    syms = []
    for i in range(st['size'] // 24):
        name, info, other, shndx, value, size = struct.unpack_from('<IBBHQQ', st['data'], i * 24)
        syms.append((cstr(strtab, name), info >> 4, info & 15, shndx, value))
    lit = [i for i, s in enumerate(secs) if s['name'] in (b'.rodata.pion_cstr_0', b'.data.pion_cstr_0')]
    if len(lit) != 1:
        fail('%s: no .rodata.pion_cstr_0 or .data.pion_cstr_0 section' % path)
    named = [i for i, s in enumerate(syms) if s[0] == b'pion_cstr_0']
    sect = [i for i, s in enumerate(syms) if s[2] == STT_SECTION and s[3] == lit[0]]
    used = {}
    for r in secs:
        if r['type'] == SHT_RELA:
            for j in range(r['size'] // 24):
                _, info, _ = struct.unpack_from('<QQq', r['data'], j * 24)
                used.setdefault(info >> 32, set()).add(info & 0xFFFFFFFF)
    if want == 'section':
        if named or not sect or sect[0] not in used:
            fail('%s: pion_cstr_0 is not referenced through its section symbol' % path)
        if R_X86_64_GOTPCREL in used[sect[0]]:
            fail('%s: GOTPCREL against a section symbol' % path)
    else:
        if len(named) != 1:
            fail('%s: pion_cstr_0 lost its name' % path)
        s = syms[named[0]]
        if s[1] != 0 or s[2] != STT_OBJECT or s[3] != lit[0] or s[4] != 0:
            fail('%s: pion_cstr_0 is not a local object at offset 0: %r' % (path, s))
        if R_X86_64_GOTPCREL not in used.get(named[0], set()):
            fail('%s: no GOTPCREL against pion_cstr_0' % path)
        for i in sect:
            if R_X86_64_GOTPCREL in used.get(i, set()):
                fail('%s: GOTPCREL against the section symbol' % path)
    print('p128 litsym %s: pion_cstr_0 referenced via its %s symbol' % (
        path.rsplit('/', 1)[-1], 'section' if want == 'section' else 'named'))


# ---------------------------------------------------------------- Wasm32 ---

class Reader:
    def __init__(self, data, pos=0, end=None):
        self.d, self.p, self.end = data, pos, len(data) if end is None else end

    def byte(self):
        if self.p >= self.end:
            fail('wasm: truncated')
        b = self.d[self.p]
        self.p += 1
        return b

    def uleb(self):
        r = shift = 0
        while True:
            b = self.byte()
            r |= (b & 0x7F) << shift
            shift += 7
            if b < 0x80:
                return r

    def sleb(self):
        r = shift = 0
        while True:
            b = self.byte()
            r |= (b & 0x7F) << shift
            shift += 7
            if b < 0x80:
                if b & 0x40:
                    r -= 1 << shift
                return r

    def take(self, n):
        if self.p + n > self.end:
            fail('wasm: truncated')
        v = self.d[self.p:self.p + n]
        self.p += n
        return v

    def name(self):
        return self.take(self.uleb()).decode()


def blocktype(r):
    b = r.d[r.p]
    if b == 0x40 or b in (0x7F, 0x7E, 0x7D, 0x7C, 0x7B, 0x70, 0x6F):
        r.p += 1
    else:
        r.sleb()


def memarg(r):
    r.uleb()
    r.uleb()


def const_expr(r, refs):
    while True:
        op = r.byte()
        if op == 0x0B:
            return
        if op in (0x41, 0x42):
            r.sleb()
        elif op == 0x44:
            r.take(8)
        elif op == 0x43:
            r.take(4)
        elif op == 0x23:
            r.uleb()
        elif op == 0xD2:
            refs.add(r.uleb())
        elif op == 0xD0:
            r.byte()
        else:
            fail('wasm: opcode 0x%02x in a constant expression' % op)


NO_IMM = set(range(0x45, 0xC5)) | {0x00, 0x01, 0x0F, 0x1A, 0x1B, 0x0B, 0x05, 0xD1}


def code_calls(r, end):
    """Direct callees and `ref.func` targets of one function body."""
    out = set()
    for _ in range(r.uleb()):
        r.uleb()
        r.byte()
    while r.p < end:
        op = r.byte()
        if op in NO_IMM:
            continue
        if op in (0x02, 0x03, 0x04):
            blocktype(r)
        elif op in (0x0C, 0x0D, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26):
            r.uleb()
        elif op == 0x0E:
            for _ in range(r.uleb() + 1):
                r.uleb()
        elif op in (0x10, 0x12):
            out.add(r.uleb())
        elif op in (0x11, 0x13):
            r.uleb()
            r.uleb()
        elif op == 0x1C:
            for _ in range(r.uleb()):
                r.byte()
        elif 0x28 <= op <= 0x3E:
            memarg(r)
        elif op in (0x3F, 0x40):
            r.byte()
        elif op == 0x41 or op == 0x42:
            r.sleb()
        elif op == 0x43:
            r.take(4)
        elif op == 0x44:
            r.take(8)
        elif op == 0xD0:
            r.byte()
        elif op == 0xD2:
            out.add(r.uleb())
        elif op == 0xFC:
            sub = r.uleb()
            if sub <= 7:
                pass
            elif sub in (8, 10, 12, 14):
                r.uleb()
                r.uleb()
            elif sub in (9, 11, 13, 15, 16, 17):
                r.uleb()
            else:
                fail('wasm: unknown 0xFC %d' % sub)
        elif op == 0xFD:
            sub = r.uleb()
            if sub <= 11 or sub in (92, 93):
                memarg(r)
            elif sub == 12 or sub == 13:
                r.take(16)
            elif 21 <= sub <= 34:
                r.byte()
            elif 84 <= sub <= 91:
                memarg(r)
                r.byte()
            else:
                pass
        elif op == 0xFE:
            sub = r.uleb()
            if sub == 3:
                r.byte()
            else:
                memarg(r)
        else:
            fail('wasm: unknown opcode 0x%02x at %d' % (op, r.p - 1))
    if r.d[end - 1] != 0x0B:
        fail('wasm: body does not end with `end`')
    return out


def check_wasm(path):
    data = open(path, 'rb').read()
    if data[:8] != b'\0asm\x01\0\0\0':
        fail('%s is not a Wasm module' % path)
    r = Reader(data, 8)
    n_imp = 0
    n_def = 0
    roots = set()
    bodies = []
    names = {}
    while r.p < len(data):
        sid = r.byte()
        size = r.uleb()
        end = r.p + size
        s = Reader(data, r.p, end)
        if sid == 2:
            for _ in range(s.uleb()):
                s.name()
                s.name()
                kind = s.byte()
                if kind == 0:
                    s.uleb()
                    n_imp += 1
                elif kind == 1:
                    s.byte()
                    lim = s.byte()
                    s.uleb()
                    if lim & 1:
                        s.uleb()
                elif kind == 2:
                    lim = s.byte()
                    s.uleb()
                    if lim & 1:
                        s.uleb()
                elif kind == 3:
                    s.byte()
                    s.byte()
                else:
                    fail('wasm: import kind %d' % kind)
        elif sid == 3:
            n_def = s.uleb()
        elif sid == 7:
            for _ in range(s.uleb()):
                s.name()
                kind = s.byte()
                idx = s.uleb()
                if kind == 0:
                    roots.add(idx)
        elif sid == 8:
            roots.add(s.uleb())
        elif sid == 9:
            for _ in range(s.uleb()):
                flags = s.uleb()
                if flags in (2, 6):
                    s.uleb()
                if flags in (0, 2, 4, 6):
                    const_expr(s, set())
                if flags in (1, 2, 3, 5, 6, 7):
                    s.byte()
                if flags < 4:
                    for _ in range(s.uleb()):
                        roots.add(s.uleb())
                elif flags < 8:
                    for _ in range(s.uleb()):
                        const_expr(s, roots)
                else:
                    fail('wasm: element segment flags %d' % flags)
        elif sid == 10:
            count = s.uleb()
            if count != n_def:
                fail('wasm: %d bodies for %d functions' % (count, n_def))
            for _ in range(count):
                bsize = s.uleb()
                bend = s.p + bsize
                bodies.append(code_calls(Reader(data, s.p, bend), bend))
                s.p = bend
        elif sid == 0:
            if s.name() == 'name':
                while s.p < end:
                    sub = s.byte()
                    ssize = s.uleb()
                    send = s.p + ssize
                    if sub == 1:
                        for _ in range(s.uleb()):
                            idx = s.uleb()
                            names[idx] = s.name()
                    s.p = send
        r.p = end
    if not bodies:
        fail('%s defines no functions' % path)
    if not names:
        fail('%s has no function name section (build with --wasm-names)' % path)
    fn_names = set(names.values())
    if '__pion_map_hash' in fn_names:
        fail('%s still emits __pion_map_hash' % path)
    if '__pion_wymix' not in fn_names:
        fail('%s does not use the Map hash path (no __pion_wymix): %r' % (path, sorted(fn_names)))
    seen = set()
    work = list(roots)
    while work:
        f = work.pop()
        if f in seen:
            continue
        seen.add(f)
        if f >= n_imp:
            work.extend(bodies[f - n_imp])
    dead = [names.get(i, '#%d' % i) for i in range(n_imp, n_imp + n_def) if i not in seen]
    if dead:
        fail('%s has unreferenced function bodies: %r' % (path, dead))
    print('p128 wasm %s: %d imports, %d bodies all reachable, no __pion_map_hash' % (
        path.rsplit('/', 1)[-1], n_imp, n_def))


if __name__ == '__main__':
    cmd = sys.argv[1] if len(sys.argv) > 1 else ''
    if cmd == 'elf' and len(sys.argv) == 3:
        check_elf(sys.argv[2])
    elif cmd == 'objcmp' and len(sys.argv) == 4:
        check_objcmp(sys.argv[2], sys.argv[3])
    elif cmd == 'tamper' and len(sys.argv) == 4:
        cmd_tamper(sys.argv[2], sys.argv[3])
    elif cmd == 'litsym' and len(sys.argv) == 4 and sys.argv[3] in ('section', 'named'):
        check_litsym(sys.argv[2], sys.argv[3])
    elif cmd == 'wasm' and len(sys.argv) == 3:
        check_wasm(sys.argv[2])
    else:
        fail('usage: check.py elf <o> | objcmp <a.o> <b.o> | tamper <in.o> <out.o> | litsym <o> section|named | wasm <wasm>')
