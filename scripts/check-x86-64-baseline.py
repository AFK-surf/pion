#!/usr/bin/env python3
"""Verify Linux x86_64 ELF binaries, objects, and archives stay on x86-64 baseline.

Primary gate: `objdump -d` disassembly scanning of every function in every ELF
object / executable / archive member. `.note.gnu.property` is often omitted when
objects are compiled with `-fcf-protection=none` or stripped, so `readelf -n`
only serves as an auxiliary check (rejecting `x86-64-v2/v3/v4` in
`x86 ISA needed:`, while allowing absent notes and `x86 ISA used:`).

Runtime-dispatched functions gated by CPUID/XGETBV are allowlisted strictly by
exact symbol name and only inside their owning runtime object or the linked
`pionc` / `pionc_linux` / `pionc_release` binary. `qbe`, `std-c-obj/*/*.o`, `libpionrt.a`, and
`libpionrt_prof.a` allow zero non-baseline instructions.

Usage:
  python3 -S scripts/check-x86-64-baseline.py [--unstripped-pair STRIPPED=UNSTRIPPED | --notes-only FILE | FILE] ...
  python3 -S scripts/check-x86-64-baseline.py --self-test
"""
import json
import os
import re
import struct
import subprocess
import sys
import tempfile
import threading

# Exact runtime-dispatched functions annotated with __attribute__((target(...)))
# and gated by CPUID/XGETBV in runtime/*.c.
RUNTIME_ALLOWLIST_BY_MEMBER = {
    "pion_simd.o": frozenset({
        "pion_fill_rgba8_avx2",
        "pion_over_solid_rgba8_avx2",
        "pion_over_rgba8_avx2",
        "pion_over_solid_mask_rgba8_avx2",
        "pion_over_mask_rgba8_avx2",
        "pion_dot_i8_avx2",
        "pion_matvec_i8_avx2",
        "pion_simd_f32_avx2",
    }),
    "pion_simd_bytes.o": frozenset({
        "pion_sb_find1_avx2",
        "pion_sb_find2_avx2",
        "pion_sb_find3_avx2",
        "pion_sb_find4_avx2",
        "pion_sb_find_as2_avx2",
        "pion_sb_find_co2_avx2",
        "pion_sb_sub_avx2",
        "pion_sb_mismatch_avx2",
        "pion_sb_chars_avx2",
        "pion_sb_ones_popcnt",
    }),
    "pion_simd_f32.o": frozenset({
        "pion_f32v_lerp_avx2",
        "pion_f32v_scaled_avx2",
        "pion_f32v_floor_avx2",
    }),
    "pion_simd_crc32.o": frozenset({
        "crc_blocks",
    }),
    "pion_simd_crc32c.o": frozenset({
        "crc32c_hw",
    }),
    "pion_simd_blake3.o": frozenset({
        "pion_b3_hash4_ssse3",
        "pion_b3_hash4_avx2",
    }),
    "pion_simd_teddy.o": frozenset({
        "pion_teddy_find1_ssse3",
        "pion_teddy_find1_avx2",
        "pion_teddy_find2_ssse3",
        "pion_teddy_find2_avx2",
    }),
    "pion_simd_csv.o": frozenset({
        "pion_csv_masks_avx2",
    }),
    "pion_cli.o": frozenset({
        "pion_cli_sha256_blocks_shani",
    }),
}

ALL_RUNTIME_ALLOWLIST = frozenset().union(*RUNTIME_ALLOWLIST_BY_MEMBER.values())

# Linked binaries that legitimately embed runtime/*.c dispatched kernels.
PIONC_BIN_NAMES = frozenset({"pionc", "pionc_linux", "pionc_release"})

CLONE_SUFFIX_RE = re.compile(r"\.(?:constprop|isra|part|cold)(?:\.\d+)?$")
BAD_ISA_LEVEL_RE = re.compile(r"\bx86-64-v[234]\b")
ISA_NEEDED_RE = re.compile(r"x86 ISA needed:\s*(.+)")
FILE_HDR_RE = re.compile(r"^(.+?):\s+file format\s+(\S+)\s*$")
READELF_FILE_RE = re.compile(r"^File:\s+(.+?)\s*$")
SECTION_RE = re.compile(r"^Disassembly of section\s+(\S+):\s*$")
SYMBOL_RE = re.compile(r"^[0-9a-fA-F]+\s+<([^>]+)>:\s*$")
INSN_LINE_RE = re.compile(
    r"^\s*[0-9a-fA-F]+:\s+([0-9a-fA-F]{2}(?: [0-9a-fA-F]{2})*)\s*(?:\t(.*))?$"
)
VEC_REG_RE = re.compile(r"%(?:ymm\d+|zmm\d+|k[0-7])\b")

LEGACY_PREFIX_BYTES = frozenset({
    "26", "2e", "36", "3e", "64", "65",  # segment overrides
    "66", "67",                          # operand / address size overrides
    "f0", "f2", "f3",                    # lock / repne / rep
})
VEX_EVEX_PREFIX_BYTES = frozenset({"c4", "c5", "62"})

ASM_PREFIX_TOKENS = frozenset({
    "lock", "rep", "repe", "repz", "repne", "repnz",
    "data16", "data32", "addr16", "addr32",
    "cs", "ds", "es", "fs", "gs", "ss",
    "notrack", "bnd",
    "rex", "rex.w", "rex.r", "rex.x", "rex.b",
    "rex.wr", "rex.wx", "rex.wb", "rex.rx", "rex.rb", "rex.xb",
    "rex.wrx", "rex.wrb", "rex.rxb", "rex.wrxb",
})

# Non-baseline x86-64 mnemonics (x86-64-v2/v3/v4, SSE3/SSSE3/SSE4.1/SSE4.2,
# BMI1/BMI2, LZCNT, POPCNT, MOVBE, PCLMUL, AES, SHA, CRC32, CMPXCHG16B, AVX*).
BAD_MNEMONIC_RE = re.compile(
    r"^(?:"
    # VEX/AVX/AVX2/AVX-512/FMA/F16C instructions (exclude baseline system verr/verw)
    r"v(?!er[rw]$)[a-z0-9_]+"
    # x86-64-v2 / v3 scalar extensions
    r"|popcnt[wlq]?|lzcnt[wlq]?|tzcnt[wlq]?|movbe[wlq]?|crc32[bwlq]?|cmpxchg16b"
    r"|andn[lq]?|bextr[lq]?|blsi[lq]?|blsmsk[lq]?|blsr[lq]?|bzhi[lq]?"
    r"|mulx[lq]?|pdep[lq]?|pext[lq]?|rorx[lq]?|sarx[lq]?|shlx[lq]?|shrx[lq]?"
    # SSE3
    r"|lddqu|addsubp[ds]|haddp[ds]|hsubp[ds]|movddup|movshdup|movsldup|fisttp(?:s|l|ll)?"
    # SSSE3
    r"|pshufb|phadd[wd]|phaddsw|phsub[wd]|phsubsw|pmaddubsw|pmulhrsw|palignr|psign[bwd]|pabs[bwd]"
    # SSE4.1
    r"|pblendvb|pblendw|blendp[ds]|blendvp[ds]|dpp[ds]|extractps|insertps|movntdqa"
    r"|mpsadbw|packusdw|pcmpeqq|phminposuw|pmaxs[bd]|pmaxu[dw]|pmins[bd]|pminu[dw]"
    r"|pmov(?:sx|zx)(?:bw|bd|bq|wd|wq|dq)|pmuldq|pmulld|ptest|roundp[ds]|rounds[ds]"
    r"|pinsr[bdq]|pextr[bdq]"
    # SSE4.2
    r"|pcmpestri|pcmpestrm|pcmpistri|pcmpistrm|pcmpgtq"
    # PCLMUL / AES / SHA / LAHF-SAHF
    r"|pclmul(?:qdq|lqlqdq|hqlqdq|lqhqdq|hqhqdq)|aes(?:enc|enclast|dec|declast|imc|keygenassist)"
    r"|sha1(?:rnds4|nexte|msg1|msg2)|sha256(?:rnds2|msg1|msg2)|lahf|sahf"
    r")$"
)


def allowlist_for(target_path, member=None):
    """Return the exact allowed non-baseline function names for an object."""
    base = os.path.basename(target_path)
    norm = target_path.replace("\\", "/")
    if "/std-c-obj/" in norm or base == "qbe":
        return frozenset()
    if member is not None:
        if base in ("libpionrt_simd.a", "libpionrt_cli.a", "libpionrt_cli_prof.a"):
            return RUNTIME_ALLOWLIST_BY_MEMBER.get(member, frozenset())
        return frozenset()
    if base in PIONC_BIN_NAMES:
        return ALL_RUNTIME_ALLOWLIST
    return RUNTIME_ALLOWLIST_BY_MEMBER.get(base, frozenset())


def is_allowed_symbol(sym, allowlist):
    if not sym or not allowlist:
        return False
    # Strip optional ELF version suffix or linker section suffix, then one GCC clone suffix.
    s = sym.split("@", 1)[0]
    if s in allowlist:
        return True
    stripped = CLONE_SUFFIX_RE.sub("", s)
    return stripped in allowlist


def check_readelf_notes(path, output):
    """Reject x86-64-v2/v3/v4 in `x86 ISA needed:` (ignore `x86 ISA used:`)."""
    errors = []
    cur = path
    for line in output.splitlines():
        m_file = READELF_FILE_RE.match(line)
        if m_file:
            cur = m_file.group(1)
            continue
        m_need = ISA_NEEDED_RE.search(line)
        if m_need:
            spec = m_need.group(1).strip()
            bad = BAD_ISA_LEVEL_RE.findall(spec)
            if bad:
                hint = ""
                if not cur.endswith((".o", ".a")) and not cur.endswith(")"):
                    hint = " (check host Scrt1.o / runner OS version)"
                errors.append(
                    f"{cur}: .note.gnu.property x86 ISA needed requires {','.join(bad)} ({spec}){hint}"
                )
    return errors


def parse_insn(bytes_str, text):
    """Return (opcode_bytes, mnemonic, operands) or None if continuation/data."""
    if not text:
        return None
    raw_text = text.split("#", 1)[0].strip()
    if not raw_text:
        return None
    tokens = raw_text.split()
    idx = 0
    while idx < len(tokens) and tokens[idx].lower() in ASM_PREFIX_TOKENS:
        idx += 1
    if idx >= len(tokens):
        return None
    mnemonic = tokens[idx].lower()
    operands = " ".join(tokens[idx + 1:])
    opcode_bytes = bytes_str.lower().split()
    return opcode_bytes, mnemonic, operands


def first_non_legacy_byte(opcode_bytes):
    for b in opcode_bytes:
        if b not in LEGACY_PREFIX_BYTES:
            return b
    return None


def legacy_escape_opcode(opcode_bytes):
    """Return '38' or '3a' for legacy [prefix*] [REX] 0f 38/3a encodings."""
    idx = 0
    while idx < len(opcode_bytes) and opcode_bytes[idx] in LEGACY_PREFIX_BYTES:
        idx += 1
    if idx < len(opcode_bytes) and opcode_bytes[idx] in (
        "40", "41", "42", "43", "44", "45", "46", "47",
        "48", "49", "4a", "4b", "4c", "4d", "4e", "4f",
    ):
        idx += 1
    if idx + 1 < len(opcode_bytes) and opcode_bytes[idx] == "0f" and opcode_bytes[idx + 1] in ("38", "3a"):
        return opcode_bytes[idx + 1]
    return None


def is_rep_bsf(opcode_bytes, mnemonic):
    """Return True for `f3 [rex] 0f bc` (`rep bsf` / `tzcnt`).

    `rep bsf` and `tzcnt` share the exact byte encoding `f3 [rex] 0f bc`, so
    GNU objdump prints GCC's baseline `-march=x86-64` `rep bsf` as `tzcnt`. On
    pre-BMI1 CPUs the `0xf3` prefix is ignored and the instruction executes as
    baseline `bsf`; on BMI1+ CPUs it executes as `tzcnt` (same result for
    non-zero operands; differs only for zero).
    """
    if not mnemonic.startswith("tzcnt"):
        return False
    if len(opcode_bytes) < 3 or opcode_bytes[0] != "f3":
        return False
    idx = 1
    if opcode_bytes[idx] in ("40", "41", "42", "43", "44", "45", "46", "47",
                             "48", "49", "4a", "4b", "4c", "4d", "4e", "4f"):
        idx += 1
    return idx + 1 < len(opcode_bytes) and opcode_bytes[idx] == "0f" and opcode_bytes[idx + 1] == "bc"


def symbol_ends_from_output(output):
    ends, member = {}, None
    for line in output.splitlines():
        m = READELF_FILE_RE.match(line)
        if m:
            got = re.search(r"\(([^()]+)\)$", m.group(1))
            member = got.group(1) if got else None
            continue
        f = line.split()
        if len(f) >= 8 and f[3] == "FUNC" and f[6].isdigit():
            start = int(f[1], 16)
            ends[(member, f[7].split("@", 1)[0], start)] = start + int(f[2], 0)
    return ends


def symbol_ends(path):
    return symbol_ends_from_output(run_tool(["readelf", "-sW", path]))


def drop_overlapping_ranges(ranges):
    """Drop any overlapping range clusters conservatively (fail closed)."""
    ordered = sorted(ranges)
    disjoint = []
    i = 0
    while i < len(ordered):
        cluster_end = ordered[i][1]
        j = i + 1
        while j < len(ordered) and ordered[j][0] < cluster_end:
            cluster_end = max(cluster_end, ordered[j][1])
            j += 1
        if j == i + 1:
            disjoint.append(ordered[i])
        i = j
    return disjoint


def find_qbe_jtbl_ranges(path, ends, allowlist_key=None):
    """Find verified QBE inline .text jump tables to skip raw offset data.

    Matches only exact `emitjtbl` sequences from vendor/qbe/amd64/elf.c:
      [cmpl $njtbl, %idx_d; jae ...]
      leaq disp32(%rip), %r11          (4c 8d 1d <disp32>)
      [movl %idx_d, %r10d]             (41/45 89 modrm)
      movslq (%r11, %idx2, 4), %r10    (4d/4f 63 14 sib)
      addq %r10, %r11                  (4d 01 d3)
      jmpq *%r11                       (41 ff e3)

    Every table entry must stay inside its owning FUNC [fn_start, fn_end) and
    never point back into the table itself. Returns sorted disjoint
    [(skip_start, skip_end), ...] ranges (including 0..3 bytes of 0x00/0x90
    alignment pad between `jmpq *%r11` and the 4-byte-aligned table).
    """
    if not ends:
        return [], {}
    try:
        secs = read_elf64_ro_alloc_sections(path)
    except (OSError, RuntimeError):
        return [], {}
    text = secs.get(".text")
    if text is None:
        return [], {}
    _sh_type, _sh_flags, text_vaddr, text_size, text_bytes = text
    text_end = text_vaddr + text_size
    allow = allowlist_for(path if allowlist_key is None else allowlist_key)

    funcs = []
    for (member, name, start), end in ends.items():
        if member is not None or end <= start:
            continue
        if is_allowed_symbol(name, allow):
            continue
        if text_vaddr <= start and end <= text_end:
            funcs.append((start, end))
    if not funcs:
        return [], {}

    def match_cmpl_before(buf, jae_off, idx_hw):
        # enc_alu_imm(0, 7, rm_reg(idx_hw), njtbl)
        reg = idx_hw & 7
        if idx_hw < 8:
            if jae_off >= 3 and buf[jae_off - 3] == 0x83 and buf[jae_off - 2] == (0xF8 | reg):
                val = struct.unpack_from("<b", buf, jae_off - 1)[0]
                return val if val > 0 else None
            if idx_hw == 0 and jae_off >= 5 and buf[jae_off - 5] == 0x3D:
                val = struct.unpack_from("<I", buf, jae_off - 4)[0]
                return val if val > 0 else None
            if jae_off >= 6 and buf[jae_off - 6] == 0x81 and buf[jae_off - 5] == (0xF8 | reg):
                val = struct.unpack_from("<I", buf, jae_off - 4)[0]
                return val if val > 0 else None
        else:
            if jae_off >= 4 and buf[jae_off - 4] == 0x41 and buf[jae_off - 3] == 0x83 and buf[jae_off - 2] == (0xF8 | reg):
                val = struct.unpack_from("<b", buf, jae_off - 1)[0]
                return val if val > 0 else None
            if jae_off >= 7 and buf[jae_off - 7] == 0x41 and buf[jae_off - 6] == 0x81 and buf[jae_off - 5] == (0xF8 | reg):
                val = struct.unpack_from("<I", buf, jae_off - 4)[0]
                return val if val > 0 else None
        return None

    def match_bounds_before(buf, lea_off, idx_hw):
        if lea_off >= 2 and buf[lea_off - 2] == 0x73:
            njtbl = match_cmpl_before(buf, lea_off - 2, idx_hw)
            if njtbl is not None:
                return njtbl
        if lea_off >= 6 and buf[lea_off - 6] == 0x0F and buf[lea_off - 5] == 0x83:
            njtbl = match_cmpl_before(buf, lea_off - 6, idx_hw)
            if njtbl is not None:
                return njtbl
        return None

    # key: (fn_start, fn_end, tbl_base) -> {"njtbl": int|None, "conflict": bool, "pad_start": int|None}
    candidates = {}
    for fn_start, fn_end in funcs:
        base_off = fn_start - text_vaddr
        fn_bytes = text_bytes[base_off:fn_end - text_vaddr]
        fn_len = len(fn_bytes)
        pos = 0
        while True:
            lea_off = fn_bytes.find(b"\x4c\x8d\x1d", pos)
            if lea_off < 0:
                break
            pos = lea_off + 1
            if lea_off + 17 > fn_len:
                continue
            disp32 = struct.unpack_from("<i", fn_bytes, lea_off + 3)[0]
            tbl_base = fn_start + lea_off + 7 + disp32
            if (tbl_base & 3) != 0 or not (fn_start <= tbl_base < fn_end):
                continue
            p = lea_off + 7
            mov_src = None
            if fn_bytes[p] in (0x41, 0x45) and fn_bytes[p + 1] == 0x89 and (fn_bytes[p + 2] & 0xC7) == 0xC2:
                mov_src = ((fn_bytes[p] & 4) << 1) | ((fn_bytes[p + 2] >> 3) & 7)
                p += 3
                if p + 10 > fn_len:
                    continue
            if not (
                fn_bytes[p] in (0x4D, 0x4F)
                and fn_bytes[p + 1] == 0x63
                and fn_bytes[p + 2] == 0x14
                and (fn_bytes[p + 3] & 0xC7) == 0x83
            ):
                continue
            idx2 = ((fn_bytes[p] & 2) << 2) | ((fn_bytes[p + 3] >> 3) & 7)
            if mov_src is not None and idx2 != 10:
                continue
            if fn_bytes[p + 4:p + 7] != b"\x4d\x01\xd3" or fn_bytes[p + 7:p + 10] != b"\x41\xff\xe3":
                continue
            tail_end = fn_start + p + 10
            orig_idx = mov_src if mov_src is not None else idx2
            njtbl = match_bounds_before(fn_bytes, lea_off, orig_idx)
            key = (fn_start, fn_end, tbl_base)
            info = candidates.get(key)
            if info is None:
                info = {"njtbl": njtbl, "conflict": False, "pad_start": None}
                candidates[key] = info
            elif njtbl is not None:
                if info["njtbl"] is None:
                    info["njtbl"] = njtbl
                elif info["njtbl"] != njtbl:
                    info["conflict"] = True
            if 0 <= tbl_base - tail_end <= 3:
                pad = text_bytes[tail_end - text_vaddr:tbl_base - text_vaddr]
                if all(b in (0x00, 0x90) for b in pad):
                    info["pad_start"] = tail_end if info["pad_start"] is None else min(info["pad_start"], tail_end)

    ranges = []
    fn_end_for_range = {}
    for (fn_start, fn_end, tbl_base), info in sorted(candidates.items(), key=lambda kv: kv[0][2]):
        if info["conflict"]:
            continue
        njtbl = info["njtbl"]
        skip_start = info["pad_start"] if info["pad_start"] is not None else tbl_base
        if njtbl is not None:
            if not (1 <= njtbl <= 65536):
                continue
            tbl_end = tbl_base + 4 * njtbl
            if tbl_end > fn_end:
                continue
            ok = True
            t_off = tbl_base - text_vaddr
            for k in range(njtbl):
                rel = struct.unpack_from("<i", text_bytes, t_off + 4 * k)[0]
                target = tbl_base + rel
                if not (fn_start <= target < fn_end) or (tbl_base <= target < tbl_end):
                    ok = False
                    break
            if not ok:
                continue
            ranges.append((skip_start, tbl_end))
            fn_end_for_range[(skip_start, tbl_end)] = fn_end
        else:
            # Bounds check elided by qbe_jtbl_bounds_proven: require owning tail.
            if info["pad_start"] is None:
                continue
            cur = tbl_base
            min_fwd = fn_end
            while cur + 4 <= fn_end and cur < min_fwd:
                rel = struct.unpack_from("<i", text_bytes, cur - text_vaddr)[0]
                target = tbl_base + rel
                if not (fn_start <= target < fn_end) or (tbl_base <= target < cur + 4):
                    break
                if target > tbl_base and target < min_fwd:
                    min_fwd = target
                cur += 4
            if cur - tbl_base >= 8:
                ranges.append((skip_start, cur))
                fn_end_for_range[(skip_start, cur)] = fn_end

    disjoint = drop_overlapping_ranges(ranges)
    return disjoint, fn_end_for_range


def redisassemble_range(path, start_addr, stop_addr):
    out = run_tool([
        "objdump", "-d",
        f"--start-address={start_addr:#x}",
        f"--stop-address={stop_addr:#x}",
        path,
    ])
    return out.splitlines()


def _insn_violation_reason(opcode_bytes, mnemonic, operands):
    lead = first_non_legacy_byte(opcode_bytes)
    esc = legacy_escape_opcode(opcode_bytes)
    if mnemonic == "(bad)":
        return f"undecodable instruction ({mnemonic})"
    if lead in VEX_EVEX_PREFIX_BYTES:
        return f"VEX/EVEX prefix 0x{lead} ({mnemonic})"
    if esc is not None:
        return f"non-baseline opcode 0f {esc} ({mnemonic})"
    if VEC_REG_RE.search(operands):
        return f"non-baseline vector/mask register ({mnemonic} {operands})"
    if mnemonic == "pextrw" and "(" in operands:
        return f"non-baseline memory-writing pextrw ({mnemonic} {operands})"
    if BAD_MNEMONIC_RE.match(mnemonic) and not is_rep_bsf(opcode_bytes, mnemonic):
        return f"non-baseline instruction ({mnemonic})"
    return None


def check_disassembly(
    target_path,
    output,
    expected_members=None,
    ends=None,
    allowlist_key=None,
    jtbl_ranges=None,
    jtbl_fn_ends=None,
    redisassemble_fn=None,
):
    """Scan objdump -d output; return (errors, seen_members, insn_count)."""
    errors = []
    seen_members = []
    key_path = target_path if allowlist_key is None else allowlist_key
    cur_label = target_path
    cur_allow = allowlist_for(key_path)
    cur_sym = ""
    cur_allowed = False
    cur_section = ""
    insn_count = 0
    saw_header = False
    cur_member = None
    allowed_end = 0
    ranges = jtbl_ranges or []
    fn_ends = jtbl_fn_ends or {}
    ri = 0
    skipped_range = None

    def scan_insn(addr, bytes_str, text):
        nonlocal cur_allowed, cur_sym, insn_count
        if cur_allowed and ends is not None and addr >= allowed_end:
            cur_allowed = False
            cur_sym = "code behind " + cur_sym
        parsed = parse_insn(bytes_str, text)
        if parsed is None:
            return
        insn_count += 1
        if cur_allowed:
            return
        opcode_bytes, mnemonic, operands = parsed
        reason = _insn_violation_reason(opcode_bytes, mnemonic, operands)
        if reason:
            fn_name = cur_sym or "<unknown>"
            errors.append(f"{cur_label}: {fn_name}: {reason}")

    def is_insn_start(m):
        return bool((m.group(2) or "").strip())

    def flush_skipped():
        nonlocal skipped_range
        if skipped_range is None:
            return
        skip_end = skipped_range[1]
        fn_end = fn_ends.get(skipped_range, skip_end)
        next_ri = ri
        while next_ri < len(ranges) and ranges[next_ri][1] <= skip_end:
            next_ri += 1
        next_skip = ranges[next_ri][0] if next_ri < len(ranges) else fn_end
        limit = min(next_skip, fn_end)
        skipped_range = None
        if redisassemble_fn is not None and skip_end < limit:
            for rline in redisassemble_fn(skip_end, limit):
                rm = INSN_LINE_RE.match(rline)
                if not rm:
                    continue
                ra = int(rline.split(":", 1)[0], 16)
                scan_insn(ra, rm.group(1), rm.group(2) or "")

    lines = output.splitlines()
    li = 0
    while li < len(lines):
        line = lines[li]
        li += 1
        m_hdr = FILE_HDR_RE.match(line)
        if m_hdr:
            flush_skipped()
            obj_name, fmt = m_hdr.group(1), m_hdr.group(2)
            saw_header = True
            if fmt != "elf64-x86-64":
                errors.append(f"{obj_name}: expected elf64-x86-64, found {fmt}")
            if expected_members is not None:
                member = cur_member = obj_name
                seen_members.append(member)
                cur_label = f"{target_path}({member})"
                cur_allow = allowlist_for(key_path, member=member)
            else:
                cur_label = obj_name
                cur_allow = allowlist_for(key_path)
            cur_sym = ""
            cur_allowed = False
            cur_section = ""
            ri = 0
            continue
        m_sec = SECTION_RE.match(line)
        if m_sec:
            flush_skipped()
            cur_section = m_sec.group(1)
            cur_sym = ""
            cur_allowed = False
            ri = 0
            continue
        m_sym = SYMBOL_RE.match(line)
        if m_sym:
            flush_skipped()
            cur_sym = m_sym.group(1)
            cur_allowed = is_allowed_symbol(cur_sym, cur_allow)
            if cur_allowed and ends is not None:
                start = int(line.split(None, 1)[0], 16)
                allowed_end = ends.get((cur_member, cur_sym.split("@", 1)[0], start), start)
            continue
        m_insn = INSN_LINE_RE.match(line)
        if not m_insn:
            continue
        addr = int(line.split(":", 1)[0], 16)
        if ranges and cur_section == ".text":
            while ri < len(ranges) and addr >= ranges[ri][1]:
                ri += 1
            if ri < len(ranges) and ranges[ri][0] <= addr < ranges[ri][1]:
                skipped_range = ranges[ri]
                continue
            if skipped_range is not None:
                skip_end = skipped_range[1]
                fn_end = fn_ends.get(skipped_range, skip_end)
                next_skip = ranges[ri][0] if ri < len(ranges) else fn_end
                skipped_range = None
                if (addr > skip_end or (addr == skip_end and not is_insn_start(m_insn))) and redisassemble_fn is not None:
                    # objdump straddled tbl_end; re-disassemble from skip_end until resync.
                    limit = min(next_skip, fn_end)
                    gap_lines = []
                    if addr < limit:
                        gap_lines.append((addr, line, m_insn))
                        while li < len(lines):
                            peek = lines[li]
                            pm = INSN_LINE_RE.match(peek)
                            if not pm:
                                break
                            pa = int(peek.split(":", 1)[0], 16)
                            if pa >= limit:
                                break
                            gap_lines.append((pa, peek, pm))
                            li += 1
                    else:
                        li -= 1
                    if skip_end < limit:
                        gap_addrs = {a for a, _l, gm in gap_lines if is_insn_start(gm)}
                        redis_lines = redisassemble_fn(skip_end, limit)
                        synced_addr = None
                        for rline in redis_lines:
                            rm = INSN_LINE_RE.match(rline)
                            if not rm:
                                continue
                            ra = int(rline.split(":", 1)[0], 16)
                            if is_insn_start(rm) and ra in gap_addrs:
                                synced_addr = ra
                                break
                            scan_insn(ra, rm.group(1), rm.group(2) or "")
                        if synced_addr is not None:
                            for ga, _gl, gm in gap_lines:
                                if ga >= synced_addr:
                                    scan_insn(ga, gm.group(1), gm.group(2) or "")
                    continue
        scan_insn(addr, m_insn.group(1), m_insn.group(2) or "")

    flush_skipped()

    if not saw_header:
        errors.append(f"{target_path}: objdump produced no elf64-x86-64 header")
    if expected_members is not None:
        if len(seen_members) != len(expected_members) or sorted(seen_members) != sorted(expected_members):
            errors.append(
                f"{target_path}: archive member mismatch (ar={expected_members}, objdump={seen_members})"
            )
    elif insn_count == 0:
        errors.append(f"{target_path}: objdump disassembled zero instructions")
    return errors, seen_members, insn_count


_LEG_ALT_B = b"|".join(sorted(x.encode("ascii") for x in LEGACY_PREFIX_BYTES))
_VEX_ALT_B = b"|".join(sorted(x.encode("ascii") for x in VEX_EVEX_PREFIX_BYTES))
_BAD_MNEM_PAT_B = BAD_MNEMONIC_RE.pattern.lstrip("^").rstrip("$").encode("ascii")
_ASM_PREF_PAT_B = b"|".join(sorted(x.encode("ascii") for x in ASM_PREFIX_TOKENS))
_HDR_START_RE = re.compile(rb"\n[^ \n]")
_BAD_OP_B_RE = re.compile(
    rb":\t(?:(?:" + _LEG_ALT_B + rb") )*(?:" + _VEX_ALT_B + rb"|(?:4[0-9a-f] )?0f (?:38|3a))(?=[ \t\n]|$)"
    rb"|:\t[0-9a-f ]*[^0-9a-f \t\n]"
)
_BAD_MNEM_B_RE = re.compile(
    rb" \t(?:"
    rb"(?:" + _BAD_MNEM_PAT_B + rb"|" + _ASM_PREF_PAT_B + rb"|pextrw|\(bad\))(?=[ \t\n#]|$)"
    rb"|[^a-z\n]"
    rb"|[a-z0-9]+[^a-z0-9 \t\n#]"
    rb")"
)
_VEC_B_RE = re.compile(rb"%[yzk]")
_EXTRA_TAB_B_RE = re.compile(rb"\t[^\n]*(?::\t|\t[^\n]*\t)")

# Strict positive allowlist of plain baseline x86-64 and SSE/SSE2 mnemonics
# that never arise from 0f 38 / 0f 3a / VEX (c4/c5) / EVEX (62) encodings.
# Prefixes (lock/rep/repz/data16/fs/...) and ambiguous mnemonics (pextrw,
# tzcnt, sahf, lahf, fisttpll, cpuid, xgetbv, (bad)) are intentionally excluded
# so any symbol containing them falls back to full raw-byte objdump -d checking.
_SAFE_BASELINE_MNEMS = frozenset({
    "adc", "add", "addb", "addl", "addq", "addw", "addsd", "addss",
    "and", "andb", "andl", "andq", "andw",
    "bsf", "bsfl", "bsfq", "bsr", "bsrl", "bsrq", "bswap",
    "bt", "btl", "btq", "btr", "btrl", "btrq", "bts", "btsl", "btsq",
    "call", "callq", "cld", "cltd", "cltq", "cmc",
    "cmova", "cmovae", "cmovb", "cmovbe", "cmove", "cmovg", "cmovge",
    "cmovl", "cmovle", "cmovne", "cmovns", "cmovs",
    "cmp", "cmpb", "cmpl", "cmpq", "cmpw", "cqto",
    "cvtsd2ss", "cvtsi2sd", "cvtsi2ss", "cvtss2sd", "cvttsd2si", "cvttss2si",
    "dec", "decl", "decq", "decw",
    "div", "divb", "divl", "divq", "divw", "divsd", "divss",
    "endbr64", "hlt",
    "idiv", "idivb", "idivl", "idivq", "idivw",
    "imul", "imull", "imulq", "imulw",
    "inc", "incb", "incl", "incq", "incw", "int3",
    "ja", "jae", "jb", "jbe", "je", "jg", "jge", "jl", "jle",
    "jmp", "jmpq", "jne", "jno", "jnp", "jns", "jo", "jp", "js",
    "lea", "leal", "leaq", "leave", "loop",
    "mov", "movabs", "movaps", "movb", "movd", "movdqa", "movdqu", "movl",
    "movq", "movsbl", "movsbq", "movsd", "movslq", "movss", "movswl", "movswq",
    "movsxd", "movups", "movw", "movzbl", "movzbq", "movzwl", "movzwq",
    "mul", "mulb", "mull", "mulq", "mulw", "mulsd", "mulss",
    "neg", "negb", "negl", "negq", "negw",
    "nop", "nopl", "nopw", "not", "notb", "notl", "notq", "notw",
    "or", "orb", "orl", "orq", "orw",
    "paddd", "pand", "pause", "pcmpeqb", "pmovmskb", "pop", "popq", "por",
    "pshufd", "pslld", "psrld", "punpcklbw", "punpckldq", "punpcklqdq",
    "punpcklwd", "push", "pushq", "pxor",
    "ret", "retq", "rol", "roll", "rolq", "ror", "rorl", "rorq",
    "sar", "sarl", "sarq", "sbb", "sbbl", "sbbq",
    "seta", "setae", "setb", "setbe", "sete", "setg", "setge", "setl",
    "setle", "setne", "setnp", "setp",
    "shl", "shll", "shlq", "shr", "shrl", "shrq",
    "std", "stos", "stosb", "stosl", "stosq",
    "sub", "subb", "subl", "subq", "subw", "subsd", "subss",
    "test", "testb", "testl", "testq", "testw",
    "ucomisd", "ucomiss", "ud2",
    "xchg", "xchgl", "xchgq",
    "xor", "xorb", "xorl", "xorq", "xorw", "xorpd", "xorps",
})


def _build_byte_trie(words):
    tree = {}
    for w in words:
        cur = tree
        for c in w:
            cur = cur.setdefault(c, {})
        cur[None] = True

    def emit(node):
        if list(node.keys()) == [None]:
            return b""
        has_end = None in node
        items = [re.escape(bytes([ch])) + emit(node[ch]) for ch in sorted(k for k in node if k is not None)]
        inner = items[0] if len(items) == 1 else b"(?:" + b"|".join(items) + b")"
        return (b"(?:" + inner + b")?") if has_end else inner

    return emit(tree)


_NON_SAFE_MNEM_B_RE = re.compile(
    rb":\t(?!" + _build_byte_trie(sorted(w.encode("ascii") for w in _SAFE_BASELINE_MNEMS)) + rb"(?:[ \n#]|$))"
)


def _run_parallel(items, fn, max_workers=4):
    if len(items) <= 1 or max_workers <= 1:
        return [fn(item) for item in items]
    n_workers = min(max_workers, len(items))
    results = [None] * len(items)
    fatal = []
    lock = threading.Lock()
    next_idx = [0]

    def worker():
        while True:
            with lock:
                if fatal or next_idx[0] >= len(items):
                    return
                idx = next_idx[0]
                next_idx[0] += 1
            try:
                results[idx] = fn(items[idx])
            except Exception as exc:
                with lock:
                    fatal.append((idx, exc))
                return

    threads = [threading.Thread(target=worker) for _ in range(n_workers)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    if fatal:
        raise min(fatal, key=lambda x: x[0])[1]
    return results


def _read_elf64_alloc_spans(path):
    """Return sorted (start, end) ranges for all non-empty SHF_ALLOC sections."""
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < 64 or data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        return None
    if struct.unpack_from("<H", data, 18)[0] != 62:
        return None
    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_shentsize, e_shnum = struct.unpack_from("<HH", data, 58)
    if e_shnum == 0 or e_shoff == 0 or e_shentsize < 64 or e_shoff + e_shnum * e_shentsize > len(data):
        return None
    spans = []
    for i in range(e_shnum):
        _sh_name, _sh_type, sh_flags, sh_addr, _sh_off, sh_size = struct.unpack_from("<IIQQQQ", data, e_shoff + i * e_shentsize)
        if (sh_flags & 2) and sh_size > 0:
            spans.append((sh_addr, sh_addr + sh_size))
    spans.sort()
    return spans


def _coalesce_ranges(ranges, max_ranges=4):
    """Merge overlapping/adjacent ranges, then merge smallest gaps until len <= max_ranges."""
    merged = []
    for s_addr, e_addr in sorted(ranges):
        if merged and s_addr <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], e_addr))
        else:
            merged.append((s_addr, e_addr))
    if max_ranges < 1 or len(merged) <= max_ranges:
        return merged
    gaps = sorted(
        ((merged[i + 1][0] - merged[i][1], i) for i in range(len(merged) - 1)),
        reverse=True,
    )
    cut_after = set(idx for _gap, idx in gaps[: max_ranges - 1])
    out = []
    start = merged[0][0]
    for i, (_s, e) in enumerate(merged):
        if i in cut_after or i == len(merged) - 1:
            out.append((start, e))
            if i + 1 < len(merged):
                start = merged[i + 1][0]
    return out


def _filter_disasm_to_ranges_bytes(raw, keep_ranges):
    """Filter raw objdump bytes to keep headers and lines whose hex address lies in keep_ranges."""
    if not keep_ranges:
        return b""
    n_keep = len(keep_ranges)
    ki = 0
    out = []
    for line in raw.splitlines(True):
        if line[:1] == b" ":
            ct = line.find(b":\t")
            if ct > 0:
                try:
                    addr = int(line[:ct], 16)
                except ValueError:
                    out.append(line)
                    continue
                while ki < n_keep and addr >= keep_ranges[ki][1]:
                    ki += 1
                if ki < n_keep and keep_ranges[ki][0] <= addr < keep_ranges[ki][1]:
                    out.append(line)
                continue
        elif b":\t" in line:
            ct = line.find(b":\t")
            try:
                addr = int(line[:ct], 16)
            except ValueError:
                out.append(line)
                continue
            while ki < n_keep and addr >= keep_ranges[ki][1]:
                ki += 1
            if ki < n_keep and keep_ranges[ki][0] <= addr < keep_ranges[ki][1]:
                out.append(line)
            continue
        out.append(line)
    return b"".join(out)


def _read_elf64_exec_section_slices(path):
    """Return list of (name, sh_addr, sh_size, file_off, bytes) for SHF_EXECINSTR sections."""
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < 64 or data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        return None
    if struct.unpack_from("<H", data, 18)[0] != 62:
        return None
    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", data, 58)
    if e_shnum == 0 or e_shoff == 0 or e_shstrndx >= e_shnum:
        return None
    if e_shentsize < 64 or e_shoff + e_shnum * e_shentsize > len(data):
        return None
    secs = [struct.unpack_from("<IIQQQQIIQQ", data, e_shoff + i * e_shentsize) for i in range(e_shnum)]
    str_off, str_size = secs[e_shstrndx][4], secs[e_shstrndx][5]
    if str_off + str_size > len(data):
        return None
    out = []
    for sh_name, sh_type, sh_flags, sh_addr, sh_off, sh_size, *_rest in secs:
        if (sh_flags & 4) and sh_type != 8 and sh_size > 0:
            if sh_off + sh_size > len(data):
                return None
            ns = str_off + sh_name
            ne = data.find(b"\0", ns, str_off + str_size)
            if ne < 0:
                return None
            name = data[ns:ne].decode("ascii", "replace")
            out.append((name, sh_addr, sh_addr + sh_size, data[sh_off:sh_off + sh_size]))
    out.sort(key=lambda x: x[1])
    return out


def _build_fallback_elf(target_path, merged, sym_labels, out_path):
    """Pack only the fallback ranges (plus their symbols) into one tiny ELF64.

    Returns True on success, or False if any range cannot be sliced cleanly from
    a single SHF_EXECINSTR section of target_path (caller falls back to direct
    objdump -d calls on target_path).
    """
    try:
        exec_secs = _read_elf64_exec_section_slices(target_path)
    except OSError:
        return False
    if not exec_secs:
        return False
    slices = []
    for s_addr, e_addr in merged:
        hit = None
        for sec_name, va0, va1, sec_bytes in exec_secs:
            if va0 <= s_addr and e_addr <= va1:
                off = s_addr - va0
                hit = (sec_name, s_addr, e_addr, sec_bytes[off:off + (e_addr - s_addr)])
                break
        if hit is None:
            return False
        slices.append(hit)

    shstr = bytearray(b"\0")
    shstr_offs = {}

    def add_shstr(name):
        if name not in shstr_offs:
            shstr_offs[name] = len(shstr)
            shstr.extend(name.encode("ascii", "replace") + b"\0")
        return shstr_offs[name]

    strtab = bytearray(b"\0")
    syms = [struct.pack("<IBBHQQ", 0, 0, 0, 0, 0, 0)]
    for sec_idx, (_sec_name, s_addr, e_addr, _buf) in enumerate(slices, start=1):
        for sym_addr in sorted(a for a in sym_labels if s_addr <= a < e_addr):
            sym_name, sym_end = sym_labels[sym_addr]
            if not sym_name:
                continue
            name_off = len(strtab)
            strtab.extend(sym_name.encode("ascii", "replace") + b"\0")
            sz = max(0, min(e_addr, sym_end) - sym_addr) if sym_end is not None else (e_addr - sym_addr)
            syms.append(struct.pack("<IBBHQQ", name_off, (1 << 4) | 2, 0, sec_idx, sym_addr, sz))

    sym_bytes = b"".join(syms)
    symtab_name = add_shstr(".symtab")
    strtab_name = add_shstr(".strtab")
    shstrtab_name = add_shstr(".shstrtab")
    sec_name_offs = [add_shstr(sn) for sn, _s, _e, _b in slices]

    blob = bytearray(64)
    sec_hdrs = [struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)]
    for (sec_name, s_addr, e_addr, buf), nm_off in zip(slices, sec_name_offs):
        off = len(blob)
        blob.extend(buf)
        sec_hdrs.append(struct.pack("<IIQQQQIIQQ", nm_off, 1, 6, s_addr, off, len(buf), 0, 0, 1, 0))

    k = len(slices)
    while len(blob) % 8:
        blob.append(0)
    sym_off = len(blob)
    blob.extend(sym_bytes)
    str_off = len(blob)
    blob.extend(strtab)
    shstr_off = len(blob)
    blob.extend(shstr)
    while len(blob) % 8:
        blob.append(0)
    sh_off = len(blob)

    sec_hdrs.append(struct.pack("<IIQQQQIIQQ", symtab_name, 2, 0, 0, sym_off, len(sym_bytes), k + 2, 1, 8, 24))
    sec_hdrs.append(struct.pack("<IIQQQQIIQQ", strtab_name, 3, 0, 0, str_off, len(strtab), 0, 0, 1, 0))
    sec_hdrs.append(struct.pack("<IIQQQQIIQQ", shstrtab_name, 3, 0, 0, shstr_off, len(shstr), 0, 0, 1, 0))
    blob.extend(b"".join(sec_hdrs))

    ehdr = bytearray(64)
    ehdr[0:4] = b"\x7fELF"
    ehdr[4] = 2
    ehdr[5] = 1
    ehdr[6] = 1
    struct.pack_into("<HHI", ehdr, 16, 2, 62, 1)  # ET_EXEC, EM_X86_64, EV_CURRENT
    struct.pack_into("<Q", ehdr, 40, sh_off)
    struct.pack_into("<HHHHHH", ehdr, 52, 64, 0, 0, 64, len(sec_hdrs), k + 3)
    blob[0:64] = ehdr

    with open(out_path, "wb") as f:
        f.write(blob)
    return True


def _run_coalesced_fallbacks(
    target_path,
    fallback_ranges,
    ends,
    allowlist_key,
    jtbl_ranges,
    jtbl_fn_ends,
    redisassemble_fn,
    sym_labels=None,
):
    """Verify all fallback ranges in 1 objdump call via a tiny synthetic ELF64.

    When target_path cannot be sliced (e.g. mocked objdump in unit tests or a
    range straddling sections), falls back to <= 4 coalesced objdump -d calls
    filtered strictly back to `merged` so errors and insn_count stay exact.
    """
    if not fallback_ranges:
        return [], 0
    merged = []
    for s_addr, e_addr in sorted(fallback_ranges):
        if merged and s_addr <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], e_addr))
        else:
            merged.append((s_addr, e_addr))
    env = dict(os.environ, LC_ALL="C")

    if sym_labels and os.path.isfile(target_path):
        with tempfile.TemporaryDirectory() as td:
            synth = os.path.join(td, "fb.elf")
            if _build_fallback_elf(target_path, merged, sym_labels, synth):
                res = subprocess.run(
                    ["objdump", "-d", synth],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    env=env,
                )
                if res.returncode != 0:
                    detail = res.stderr.decode("utf-8", "replace").strip()
                    raise RuntimeError(f"objdump -d {synth} (fallback slices of {target_path}) failed (exit {res.returncode}): {detail}")
                synth_redis = (lambda s, e: redisassemble_range(synth, s, e)) if redisassemble_fn is not None else None
                fb_errs, _, fb_cnt = check_disassembly(
                    target_path,
                    res.stdout.decode("utf-8", "replace"),
                    ends=ends,
                    allowlist_key=allowlist_key,
                    jtbl_ranges=jtbl_ranges,
                    jtbl_fn_ends=jtbl_fn_ends,
                    redisassemble_fn=synth_redis,
                )
                # Normalize synthetic temp path prefix in any diagnostics back to target_path.
                fb_errs = [e.replace(synth, target_path) for e in fb_errs]
                return fb_errs, fb_cnt

    coalesced = _coalesce_ranges(merged, max_ranges=4)
    need_filter = len(coalesced) < len(merged)

    def run_fallback(rng):
        s_addr, e_addr = rng
        res = subprocess.run(
            [
                "objdump", "-d",
                f"--start-address={s_addr:#x}",
                f"--stop-address={e_addr:#x}",
                target_path,
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        if res.returncode != 0:
            detail = res.stderr.decode("utf-8", "replace").strip()
            raise RuntimeError(f"objdump -d {target_path} failed (exit {res.returncode}): {detail}")
        out_b = res.stdout
        if need_filter:
            out_b = _filter_disasm_to_ranges_bytes(out_b, merged)
        return check_disassembly(
            target_path,
            out_b.decode("utf-8", "replace"),
            ends=ends,
            allowlist_key=allowlist_key,
            jtbl_ranges=jtbl_ranges,
            jtbl_fn_ends=jtbl_fn_ends,
            redisassemble_fn=redisassemble_fn,
        )

    errors = []
    insn_count = 0
    for r_errs, _, r_cnt in _run_parallel(coalesced, run_fallback, max_workers=4):
        errors.extend(r_errs)
        insn_count += r_cnt
    return errors, insn_count


def _split_exec_ranges(target_path, ends):
    """Return disjoint (start, stop) ranges covering all SHF_EXECINSTR sections, or None."""
    if not ends:
        return None
    try:
        secs = read_elf64_ro_alloc_sections(target_path)
        all_alloc = _read_elf64_alloc_spans(target_path)
    except (OSError, RuntimeError):
        return None
    if not all_alloc:
        return None
    exec_secs = [
        (sn, va, va + sz)
        for sn, (_st, fl, va, sz, _b) in secs.items()
        if (fl & 4) and sz > 0
    ]
    if not exec_secs:
        return None
    exec_secs.sort(key=lambda x: x[1])
    # Ensure sections do not overlap.
    for (_, _, e0), (_, s1, _) in zip(exec_secs, exec_secs[1:]):
        if s1 < e0:
            return None
    text_secs = [x for x in exec_secs if x[0] == ".text" and (x[2] - x[1]) > 1_000_000]
    if len(text_secs) != 1:
        return None
    _, t_start, t_end = text_secs[0]
    spans = sorted(
        (st, en)
        for (m, _n, st), en in ends.items()
        if m is None and en > st and st < t_end and en > t_start
    )
    if len(spans) < 4:
        return None
    # Collect candidate starts inside .text that no FUNC span strictly straddles.
    safe_pts = []
    max_end = t_start
    for st, en in spans:
        if t_start < st < t_end and st >= max_end:
            safe_pts.append(st)
        if en > max_end:
            max_end = en
    if len(safe_pts) < 3:
        return None
    cuts = [t_start]
    for k in (1, 2, 3):
        target = t_start + (t_end - t_start) * k // 4
        pt = min(safe_pts, key=lambda x: abs(x - target))
        if pt > cuts[-1]:
            cuts.append(pt)
    if len(cuts) < 3:
        return None
    cuts.append(t_end)
    raw_ranges = []
    for sn, s0, s1 in exec_secs:
        if sn == ".text":
            for a, b in zip(cuts, cuts[1:]):
                raw_ranges.append((a, b))
        else:
            raw_ranges.append((s0, s1))
    # Merge adjacent exec sections when no non-exec SHF_ALLOC section sits in the gap
    # so tiny .init/.fini/.text.startup/.text.unlikely/.plt sections share the 4 workers
    # instead of each spawning another objdump process over the whole ELF.
    def has_intervening_alloc(gap_lo, gap_hi):
        if gap_lo >= gap_hi:
            return False
        for a0, a1 in all_alloc:
            if a1 <= gap_lo:
                continue
            if a0 >= gap_hi:
                break
            return True
        return False

    merged_exec = []
    for s0, s1 in raw_ranges:
        if merged_exec and not has_intervening_alloc(merged_exec[-1][1], s0):
            # Keep the 4 .text cuts separate; absorb only non-.text neighbors into ends.
            prev_s, prev_e = merged_exec[-1]
            if (prev_s >= t_start and prev_e <= t_end) and (s0 >= t_start and s1 <= t_end):
                merged_exec.append((s0, s1))
            else:
                merged_exec[-1] = (prev_s, s1)
        else:
            merged_exec.append((s0, s1))
    sec_ends = {sn: va + sz for sn, (_st, _fl, va, sz, _b) in secs.items()}
    return merged_exec, sec_ends


def _check_nsri_disassembly(
    target_path,
    raw,
    ends=None,
    allowlist_key=None,
    jtbl_ranges=None,
    jtbl_fn_ends=None,
    redisassemble_fn=None,
    check_full_nsri=True,
    allow_small=False,
    sec_ends_cache=None,
    check_nonzero=True,
    out_fallback_ranges=None,
):
    """Fast pass over `objdump -d --no-show-raw-insn` for single ELFs.

    Returns `(errors, seen_members, insn_count)` when verified (including exact
    raw-byte re-disassembly of the small subset of non-allowlisted / prefixed /
    jump-table / SIMD symbols), or `None` to fall back to full `objdump -d`.
    """
    if not raw or (not allow_small and len(raw) < 65536) or not raw.isascii() or b"\r" in raw:
        return None
    if check_full_nsri and raw.count(b"\t") != raw.count(b":\t"):
        return None

    hdr_starts = [0] if raw[0] not in (32, 10) else []
    hdr_starts.extend(m.start() + 1 for m in _HDR_START_RE.finditer(raw))
    hdr_starts.append(len(raw))
    n_segs = len(hdr_starts) - 1

    # Single C-level pass over the full buffer for non-safe mnemonics and vector regs.
    hit_positions = sorted(
        [m.start() for m in _NON_SAFE_MNEM_B_RE.finditer(raw)]
        + [m.start() for m in _VEC_B_RE.finditer(raw)]
    )
    n_hits = len(hit_positions)
    hi_idx = 0

    key_path = target_path if allowlist_key is None else allowlist_key
    cur_allow = allowlist_for(key_path)
    cur_sym = ""
    cur_sym_start = None
    cur_allowed = False
    cur_section = ""
    saw_header = False
    ranges = jtbl_ranges or []
    n_ranges = len(ranges)
    ri = 0
    insn_count = 0
    fallback_ranges = []
    fallback_syms = {}

    seg_meta = []
    for si in range(n_segs):
        seg_start = hdr_starts[si]
        seg_end = hdr_starts[si + 1]
        nl1 = raw.find(b"\n", seg_start, seg_end)
        if nl1 < 0:
            hdr_b = raw[seg_start:seg_end]
            body_start = seg_end
        else:
            hdr_b = raw[seg_start:nl1]
            body_start = nl1 + 1
        sym_start_here = None
        kind = None
        val = None
        if hdr_b:
            sline = hdr_b.decode("ascii")
            m_hdr = FILE_HDR_RE.match(sline)
            if m_hdr:
                kind, val = "hdr", (m_hdr.group(1), m_hdr.group(2))
            else:
                m_sec = SECTION_RE.match(sline)
                if m_sec:
                    kind, val = "sec", m_sec.group(1)
                else:
                    m_sym = SYMBOL_RE.match(sline)
                    if m_sym:
                        kind = "sym"
                        sym_start_here = int(sline.split(None, 1)[0], 16)
                        val = (m_sym.group(1), sym_start_here)
                    else:
                        return None
        seg_meta.append((kind, val, body_start, seg_end))

    errors = []
    sec_ends = sec_ends_cache
    for si, (kind, val, body_start, seg_end) in enumerate(seg_meta):
        if kind == "hdr":
            obj_name, fmt = val
            saw_header = True
            if fmt != "elf64-x86-64":
                errors.append(f"{obj_name}: expected elf64-x86-64, found {fmt}")
            cur_sym = ""
            cur_sym_start = None
            cur_allowed = False
            cur_section = ""
            ri = 0
        elif kind == "sec":
            cur_section = val
            cur_sym = ""
            cur_sym_start = None
            cur_allowed = False
            ri = 0
        elif kind == "sym":
            cur_sym, cur_sym_start = val
            cur_allowed = is_allowed_symbol(cur_sym, cur_allow)

        if body_start >= seg_end:
            continue
        body_end = seg_end
        while body_end > body_start and raw[body_end - 1] == 10:
            body_end -= 1
        if body_end <= body_start:
            continue
        if raw.find(b"\t", body_start, body_end) < 0:
            if raw[body_start:body_end].strip():
                return None
            continue

        while hi_idx < n_hits and hit_positions[hi_idx] < body_start:
            hi_idx += 1
        has_hit = hi_idx < n_hits and hit_positions[hi_idx] < seg_end

        touches_jtbl = False
        first_addr = None
        last_addr = None
        need_addrs = has_hit or cur_allowed or (n_ranges and cur_section == ".text" and ri < n_ranges)
        if need_addrs:
            end_pos = body_end
            last_start = body_start
            while end_pos > body_start:
                prev_nl = raw.rfind(b"\n", body_start, end_pos)
                cand_start = prev_nl + 1 if prev_nl >= body_start else body_start
                if cand_start < end_pos:
                    last_start = cand_start
                    break
                end_pos = prev_nl
            ft1 = raw.find(b":\t", body_start, body_end)
            lt1 = raw.find(b":\t", last_start, end_pos)
            if ft1 < 0 or lt1 < 0:
                return None
            try:
                first_addr = int(raw[body_start:ft1], 16)
                last_addr = int(raw[last_start:lt1], 16)
            except ValueError:
                return None
            if n_ranges and cur_section == ".text" and ri < n_ranges:
                while ri < n_ranges and first_addr >= ranges[ri][1]:
                    ri += 1
                if ri < n_ranges and last_addr >= ranges[ri][0]:
                    touches_jtbl = True

        n_ct = raw.count(b":\t", body_start, body_end)
        n_nl = raw.count(b"\n", body_start, body_end)
        n_sp = (1 if raw[body_start] == 32 else 0) + raw.count(b"\n ", body_start, body_end)
        clean_shape = (
            n_ct == n_nl + 1
            and n_sp == n_ct
            and raw.find(b"\t\n", body_start, body_end) < 0
            and raw[body_end - 1] != 9
        )
        if not clean_shape or has_hit or cur_allowed or touches_jtbl:
            if cur_sym_start is None or not clean_shape:
                return None
            # Bound the raw re-disassembly range strictly past the last decoded byte.
            stop_addr = None
            if si + 1 < len(seg_meta) and seg_meta[si + 1][0] == "sym":
                cand_stop = seg_meta[si + 1][1][1]
                if last_addr is None or cand_stop > last_addr:
                    stop_addr = cand_stop
            if stop_addr is None and ends is not None:
                cand_stop = ends.get((None, cur_sym.split("@", 1)[0], cur_sym_start))
                if cand_stop is not None and (last_addr is None or cand_stop > last_addr):
                    stop_addr = cand_stop
            if stop_addr is None and cur_section:
                if sec_ends is None:
                    try:
                        sec_ends = {
                            sn: vaddr + sz
                            for sn, (_st, _sf, vaddr, sz, _sb) in read_elf64_ro_alloc_sections(target_path).items()
                        }
                    except (OSError, RuntimeError):
                        sec_ends = {}
                cand_stop = sec_ends.get(cur_section)
                if cand_stop is not None and (last_addr is None or cand_stop > last_addr):
                    stop_addr = cand_stop
            if stop_addr is None or stop_addr <= cur_sym_start:
                return None
            fallback_ranges.append((cur_sym_start, stop_addr))
            fallback_syms[cur_sym_start] = (cur_sym, stop_addr)
            if len(fallback_ranges) > 128:
                return None
            continue

        insn_count += n_ct

    if not saw_header:
        return None
    if fallback_ranges:
        if out_fallback_ranges is not None:
            out_fallback_ranges.append((fallback_ranges, fallback_syms))
        else:
            fb_errs, fb_cnt = _run_coalesced_fallbacks(
                target_path,
                fallback_ranges,
                ends=ends,
                allowlist_key=allowlist_key,
                jtbl_ranges=jtbl_ranges,
                jtbl_fn_ends=jtbl_fn_ends,
                redisassemble_fn=redisassemble_fn,
                sym_labels=fallback_syms,
            )
            errors.extend(fb_errs)
            insn_count += fb_cnt

    if check_nonzero and insn_count == 0:
        errors.append(f"{target_path}: objdump disassembled zero instructions")
    return errors, [], insn_count


def _check_raw_disassembly(
    target_path,
    raw,
    expected_members=None,
    ends=None,
    allowlist_key=None,
    jtbl_ranges=None,
    jtbl_fn_ends=None,
    redisassemble_fn=None,
    allow_small=False,
    check_nonzero=True,
):
    if not raw or (not allow_small and len(raw) < 65536) or not raw.isascii() or b"\r" in raw:
        return check_disassembly(
            target_path,
            raw.decode("utf-8", "replace"),
            expected_members=expected_members,
            ends=ends,
            allowlist_key=allowlist_key,
            jtbl_ranges=jtbl_ranges,
            jtbl_fn_ends=jtbl_fn_ends,
            redisassemble_fn=redisassemble_fn,
        )

    errors = []
    seen_members = []
    key_path = target_path if allowlist_key is None else allowlist_key
    cur_label = target_path
    cur_allow = allowlist_for(key_path)
    cur_sym = ""
    cur_allowed = False
    cur_section = ""
    insn_count = 0
    saw_header = False
    cur_member = None
    allowed_end = 0
    ranges = jtbl_ranges or []
    fn_ends = jtbl_fn_ends or {}
    n_ranges = len(ranges)
    ri = 0
    skipped_range = None
    has_ends = ends is not None

    def scan_insn(addr, bytes_str, text):
        nonlocal cur_allowed, cur_sym, insn_count
        if cur_allowed and has_ends and addr >= allowed_end:
            cur_allowed = False
            cur_sym = "code behind " + cur_sym
        parsed = parse_insn(bytes_str, text)
        if parsed is None:
            return
        insn_count += 1
        if cur_allowed:
            return
        opcode_bytes, mnemonic, operands = parsed
        reason = _insn_violation_reason(opcode_bytes, mnemonic, operands)
        if reason:
            fn_name = cur_sym or "<unknown>"
            errors.append(f"{cur_label}: {fn_name}: {reason}")

    def is_insn_start(m):
        return bool((m.group(2) or "").strip())

    def flush_skipped():
        nonlocal skipped_range
        if skipped_range is None:
            return
        skip_end = skipped_range[1]
        fn_end = fn_ends.get(skipped_range, skip_end)
        next_ri = ri
        while next_ri < n_ranges and ranges[next_ri][1] <= skip_end:
            next_ri += 1
        next_skip = ranges[next_ri][0] if next_ri < n_ranges else fn_end
        limit = min(next_skip, fn_end)
        skipped_range = None
        if redisassemble_fn is not None and skip_end < limit:
            for rline in redisassemble_fn(skip_end, limit):
                rm = INSN_LINE_RE.match(rline)
                if not rm:
                    continue
                ra = int(rline.split(":", 1)[0], 16)
                scan_insn(ra, rm.group(1), rm.group(2) or "")

    def scan_body_exact(body):
        nonlocal ri, skipped_range
        blines = body.decode("ascii").split("\n")
        bi = 0
        nb = len(blines)
        while bi < nb:
            sline = blines[bi]
            bi += 1
            if not sline:
                continue
            m_insn = INSN_LINE_RE.match(sline)
            if not m_insn:
                continue
            addr = int(sline.split(":", 1)[0], 16)
            if n_ranges and cur_section == ".text":
                while ri < n_ranges and addr >= ranges[ri][1]:
                    ri += 1
                if ri < n_ranges and ranges[ri][0] <= addr < ranges[ri][1]:
                    skipped_range = ranges[ri]
                    continue
                if skipped_range is not None:
                    skip_end = skipped_range[1]
                    fn_end = fn_ends.get(skipped_range, skip_end)
                    next_skip = ranges[ri][0] if ri < n_ranges else fn_end
                    skipped_range = None
                    if (addr > skip_end or (addr == skip_end and not is_insn_start(m_insn))) and redisassemble_fn is not None:
                        limit = min(next_skip, fn_end)
                        gap_lines = []
                        if addr < limit:
                            gap_lines.append((addr, sline, m_insn))
                            while bi < nb:
                                peek = blines[bi]
                                pm = INSN_LINE_RE.match(peek)
                                if not pm:
                                    break
                                pa = int(peek.split(":", 1)[0], 16)
                                if pa >= limit:
                                    break
                                gap_lines.append((pa, peek, pm))
                                bi += 1
                        else:
                            bi -= 1
                        if skip_end < limit:
                            gap_addrs = {a for a, _l, gm in gap_lines if is_insn_start(gm)}
                            redis_lines = redisassemble_fn(skip_end, limit)
                            synced_addr = None
                            for rline in redis_lines:
                                rm = INSN_LINE_RE.match(rline)
                                if not rm:
                                    continue
                                ra = int(rline.split(":", 1)[0], 16)
                                if is_insn_start(rm) and ra in gap_addrs:
                                    synced_addr = ra
                                    break
                                scan_insn(ra, rm.group(1), rm.group(2) or "")
                            if synced_addr is not None:
                                for ga, _gl, gm in gap_lines:
                                    if ga >= synced_addr:
                                        scan_insn(ga, gm.group(1), gm.group(2) or "")
                        continue
            scan_insn(addr, m_insn.group(1), m_insn.group(2) or "")

    hdr_starts = [0] if raw[0] not in (32, 10) else []
    hdr_starts.extend(m.start() + 1 for m in _HDR_START_RE.finditer(raw))
    hdr_starts.append(len(raw))

    n_segs = len(hdr_starts) - 1
    bad_op_search = _BAD_OP_B_RE.finditer
    bad_mnem_search = _BAD_MNEM_B_RE.finditer
    vec_search = _VEC_B_RE.finditer
    extra_tab_search = _EXTRA_TAB_B_RE.search

    for si in range(n_segs):
        seg_start = hdr_starts[si]
        seg_end = hdr_starts[si + 1]
        nl1 = raw.find(b"\n", seg_start, seg_end)
        if nl1 < 0:
            hdr_b = raw[seg_start:seg_end]
            body_start = seg_end
        else:
            hdr_b = raw[seg_start:nl1]
            body_start = nl1 + 1

        if hdr_b:
            sline = hdr_b.decode("ascii")
            m_hdr = FILE_HDR_RE.match(sline)
            if m_hdr:
                flush_skipped()
                obj_name, fmt = m_hdr.group(1), m_hdr.group(2)
                saw_header = True
                if fmt != "elf64-x86-64":
                    errors.append(f"{obj_name}: expected elf64-x86-64, found {fmt}")
                if expected_members is not None:
                    member = cur_member = obj_name
                    seen_members.append(member)
                    cur_label = f"{target_path}({member})"
                    cur_allow = allowlist_for(key_path, member=member)
                else:
                    cur_label = obj_name
                    cur_allow = allowlist_for(key_path)
                cur_sym = ""
                cur_allowed = False
                cur_section = ""
                ri = 0
            else:
                m_sec = SECTION_RE.match(sline)
                if m_sec:
                    flush_skipped()
                    cur_section = m_sec.group(1)
                    cur_sym = ""
                    cur_allowed = False
                    ri = 0
                else:
                    m_sym = SYMBOL_RE.match(sline)
                    if m_sym:
                        flush_skipped()
                        cur_sym = m_sym.group(1)
                        cur_allowed = is_allowed_symbol(cur_sym, cur_allow)
                        if cur_allowed and has_ends:
                            start = int(sline.split(None, 1)[0], 16)
                            allowed_end = ends.get((cur_member, cur_sym.split("@", 1)[0], start), start)
                    else:
                        scan_body_exact(hdr_b)

        if body_start >= seg_end:
            continue
        body = raw[body_start:seg_end]
        if body.endswith(b"\n"):
            body = body[:-1]
        if not body or b"\t" not in body:
            if body.strip():
                scan_body_exact(body)
            continue

        touches_jtbl = False
        if skipped_range is not None:
            touches_jtbl = True
        elif n_ranges and cur_section == ".text" and ri < n_ranges:
            end_pos = len(body)
            last_line = body
            while end_pos > 0:
                prev_nl = body.rfind(b"\n", 0, end_pos)
                cand = body[prev_nl + 1:end_pos]
                if cand:
                    last_line = cand
                    break
                end_pos = prev_nl
            lt1 = last_line.find(b":\t")
            ft1 = body.find(b":\t")
            if lt1 < 0 or ft1 < 0:
                touches_jtbl = True
            else:
                try:
                    first_addr = int(body[:ft1], 16)
                    last_addr = int(last_line[:lt1], 16)
                    while ri < n_ranges and first_addr >= ranges[ri][1]:
                        ri += 1
                    if ri < n_ranges and last_addr >= ranges[ri][0]:
                        touches_jtbl = True
                except ValueError:
                    touches_jtbl = True

        if cur_allowed or touches_jtbl:
            scan_body_exact(body)
            continue

        n_ct = body.count(b":\t")
        n_tab = body.count(b"\t")
        n_sp = (1 if body[0] == 32 else 0) + body.count(b"\n ")
        # Require every second tab to be preceded by space (" \t") so _BAD_MNEM_B_RE never scans opcode hex.
        if (
            n_sp != n_ct
            or n_tab < n_ct
            or n_tab > 2 * n_ct
            or body.count(b" \t") != n_tab - n_ct
            or b"\t\n" in body
            or body.endswith(b"\t")
            or extra_tab_search(body) is not None
        ):
            scan_body_exact(body)
            continue

        flagged = None
        for rx in (bad_op_search, bad_mnem_search, vec_search):
            for m in rx(body):
                ls = body.rfind(b"\n", 0, m.start()) + 1
                le = body.find(b"\n", m.end())
                if le < 0:
                    le = len(body)
                if flagged is None:
                    flagged = {ls: le}
                else:
                    flagged[ls] = le

        if not flagged:
            insn_count += n_tab - n_ct
            continue

        sub = 0
        for ls in sorted(flagged):
            le = flagged[ls]
            if body.count(b"\t", ls, le) == 2:
                sub += 1
            fline = body[ls:le].decode("ascii")
            fm = INSN_LINE_RE.match(fline)
            if fm:
                scan_insn(int(fline.split(":", 1)[0], 16), fm.group(1), fm.group(2) or "")
        insn_count += (n_tab - n_ct) - sub

    flush_skipped()
    if not saw_header:
        errors.append(f"{target_path}: objdump produced no elf64-x86-64 header")
    if expected_members is not None:
        if len(seen_members) != len(expected_members) or sorted(seen_members) != sorted(expected_members):
            errors.append(
                f"{target_path}: archive member mismatch (ar={expected_members}, objdump={seen_members})"
            )
    elif check_nonzero and insn_count == 0:
        errors.append(f"{target_path}: objdump disassembled zero instructions")
    return errors, seen_members, insn_count


def check_disassembly_file(
    target_path,
    expected_members=None,
    ends=None,
    allowlist_key=None,
    jtbl_ranges=None,
    jtbl_fn_ends=None,
    redisassemble_fn=None,
):
    """Run `objdump -d` via a binary pipe and scan clean symbol bodies with C-level regexes."""
    env = dict(os.environ, LC_ALL="C")
    raw = None
    if expected_members is None:
        split = _split_exec_ranges(target_path, ends)
        if split is not None:
            ranges, sec_ends = split

            # Scan all exec chunks with `--no-show-raw-insn` first, pool every
            # fallback range across chunks, then verify them via a single
            # synthetic ELF64 `objdump -d` call (or <= 4 coalesced calls when
            # slicing is unavailable).
            def run_chunk(rng):
                s_addr, e_addr = rng
                res = subprocess.run(
                    [
                        "objdump", "-d", "--no-show-raw-insn",
                        f"--start-address={s_addr:#x}",
                        f"--stop-address={e_addr:#x}",
                        target_path,
                    ],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    env=env,
                )
                if res.returncode != 0:
                    return None
                chunk_raw = res.stdout
                if not chunk_raw or chunk_raw.count(b"\t") != chunk_raw.count(b":\t"):
                    return None
                chunk_fb = []
                parsed = _check_nsri_disassembly(
                    target_path,
                    chunk_raw,
                    ends=ends,
                    allowlist_key=allowlist_key,
                    jtbl_ranges=jtbl_ranges,
                    jtbl_fn_ends=jtbl_fn_ends,
                    redisassemble_fn=redisassemble_fn,
                    check_full_nsri=False,
                    allow_small=True,
                    sec_ends_cache=sec_ends,
                    check_nonzero=False,
                    out_fallback_ranges=chunk_fb,
                )
                if parsed is None:
                    return None
                return parsed[0], parsed[2], chunk_fb

            chunk_results = _run_parallel(ranges, run_chunk, max_workers=4)
            if all(r is not None for r in chunk_results):
                all_errs = []
                total_cnt = 0
                all_fb = []
                all_fb_syms = {}
                for c_errs, c_cnt, c_fb in chunk_results:
                    all_errs.extend(c_errs)
                    total_cnt += c_cnt
                    for fb_list, fb_sym_map in c_fb:
                        all_fb.extend(fb_list)
                        all_fb_syms.update(fb_sym_map)
                if all_fb:
                    fb_errs, fb_cnt = _run_coalesced_fallbacks(
                        target_path,
                        all_fb,
                        ends=ends,
                        allowlist_key=allowlist_key,
                        jtbl_ranges=jtbl_ranges,
                        jtbl_fn_ends=jtbl_fn_ends,
                        redisassemble_fn=redisassemble_fn,
                        sym_labels=all_fb_syms,
                    )
                    all_errs.extend(fb_errs)
                    total_cnt += fb_cnt
                if total_cnt == 0:
                    all_errs.append(f"{target_path}: objdump disassembled zero instructions")
                return all_errs, [], total_cnt
        res = subprocess.run(
            ["objdump", "-d", "--no-show-raw-insn", target_path],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        if res.returncode != 0:
            detail = res.stderr.decode("utf-8", "replace").strip()
            raise RuntimeError(f"objdump -d {target_path} failed (exit {res.returncode}): {detail}")
        nsri_raw = res.stdout
        if nsri_raw and nsri_raw.count(b"\t") == nsri_raw.count(b":\t"):
            fast_res = _check_nsri_disassembly(
                target_path,
                nsri_raw,
                ends=ends,
                allowlist_key=allowlist_key,
                jtbl_ranges=jtbl_ranges,
                jtbl_fn_ends=jtbl_fn_ends,
                redisassemble_fn=redisassemble_fn,
                check_full_nsri=False,
            )
            if fast_res is not None:
                return fast_res
        elif nsri_raw and len(nsri_raw) >= 65536 and nsri_raw.isascii() and b"\r" not in nsri_raw:
            # Mocked objdump ignored --no-show-raw-insn and emitted raw bytes directly.
            if nsri_raw.count(b" \t") > 0:
                raw = nsri_raw
    if raw is None:
        res = subprocess.run(
            ["objdump", "-d", target_path],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        if res.returncode != 0:
            detail = res.stderr.decode("utf-8", "replace").strip()
            raise RuntimeError(f"objdump -d {target_path} failed (exit {res.returncode}): {detail}")
        raw = res.stdout

    return _check_raw_disassembly(
        target_path,
        raw,
        expected_members=expected_members,
        ends=ends,
        allowlist_key=allowlist_key,
        jtbl_ranges=jtbl_ranges,
        jtbl_fn_ends=jtbl_fn_ends,
        redisassemble_fn=redisassemble_fn,
    )


def run_tool(argv):
    env = dict(os.environ, LC_ALL="C")
    res = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
    if res.returncode != 0:
        detail = (res.stderr or res.stdout).strip()
        raise RuntimeError(f"{' '.join(argv)} failed (exit {res.returncode}): {detail}")
    return res.stdout


def has_symtab(path):
    return "Symbol table '.symtab'" in run_tool(["readelf", "-sW", path])


def read_elf64_ro_alloc_sections(path):
    """Read SHF_ALLOC non-note, non-nobits executable or read-only sections of an ELF64 x86-64 file."""
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < 64 or data[:4] != b"\x7fELF":
        raise RuntimeError(f"{path}: not an ELF file")
    if data[4] != 2 or data[5] != 1:
        raise RuntimeError(f"{path}: expected little-endian ELF64")
    e_machine = struct.unpack_from("<H", data, 18)[0]
    if e_machine != 62:
        raise RuntimeError(f"{path}: expected EM_X86_64 (62), found {e_machine}")
    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", data, 58)
    if e_shnum == 0 or e_shoff == 0 or e_shstrndx >= e_shnum:
        raise RuntimeError(f"{path}: missing ELF section header table")
    if e_shentsize < 64 or e_shoff + e_shnum * e_shentsize > len(data):
        raise RuntimeError(f"{path}: truncated ELF section header table")
    secs = [struct.unpack_from("<IIQQQQIIQQ", data, e_shoff + i * e_shentsize) for i in range(e_shnum)]
    str_off, str_size = secs[e_shstrndx][4], secs[e_shstrndx][5]
    if str_off + str_size > len(data):
        raise RuntimeError(f"{path}: truncated section string table")
    out = {}
    for sh_name, sh_type, sh_flags, sh_addr, sh_off, sh_size, _sh_link, _sh_info, _sh_align, _sh_ent in secs:
        name_start = str_off + sh_name
        name_end = data.find(b"\0", name_start, str_off + str_size)
        if name_end < 0:
            raise RuntimeError(f"{path}: unterminated section name")
        name = data[name_start:name_end].decode("ascii", "replace")
        # SHF_ALLOC=2, SHF_WRITE=1, SHF_EXECINSTR=4, SHT_NOTE=7, SHT_NOBITS=8
        if (sh_flags & 2) and sh_type not in (7, 8) and ((sh_flags & 4) or not (sh_flags & 1)):
            if sh_off + sh_size > len(data):
                raise RuntimeError(f"{path}: truncated section {name}")
            if name in out:
                raise RuntimeError(f"{path}: duplicate section {name}")
            out[name] = (sh_type, sh_flags, sh_addr, sh_size, data[sh_off:sh_off + sh_size])
    return out


def compare_stripped_pair(stripped, unstripped):
    errors = []
    try:
        s_secs = read_elf64_ro_alloc_sections(stripped)
        u_secs = read_elf64_ro_alloc_sections(unstripped)
    except RuntimeError as exc:
        return [str(exc)]
    if ".text" not in s_secs or s_secs[".text"][3] == 0:
        errors.append(f"{stripped}: missing or empty .text section")
    if ".text" not in u_secs or u_secs[".text"][3] == 0:
        errors.append(f"{unstripped}: missing or empty .text section")
    if sorted(s_secs) != sorted(u_secs):
        only_s = sorted(set(s_secs) - set(u_secs))
        only_u = sorted(set(u_secs) - set(s_secs))
        errors.append(f"{stripped} vs {unstripped}: SHF_ALLOC section set mismatch (only_stripped={only_s}, only_unstripped={only_u})")
    for name in sorted(set(s_secs) & set(u_secs)):
        if s_secs[name] != u_secs[name]:
            errors.append(f"{stripped} vs {unstripped}: section {name} differs")
    return errors


def check_notes_only(path):
    if not os.path.isfile(path):
        return [f"{path}: file not found"], 0
    notes_out = run_tool(["readelf", "-n", path])
    return check_readelf_notes(path, notes_out), 0


def check_unstripped_pair(stripped, unstripped):
    errors = []
    for p in (stripped, unstripped):
        if not os.path.isfile(p):
            errors.append(f"{p}: file not found")
    if errors:
        return errors, 0
    errors.extend(compare_stripped_pair(stripped, unstripped))
    symtab_out = run_tool(["readelf", "-sW", unstripped])
    if "Symbol table '.symtab'" not in symtab_out:
        errors.append(f"{unstripped}: unstripped copy is missing .symtab")
    errors.extend(check_readelf_notes(stripped, run_tool(["readelf", "-n", stripped])))
    errors.extend(check_readelf_notes(unstripped, run_tool(["readelf", "-n", unstripped])))
    ends = symbol_ends_from_output(symtab_out)
    jtbl_ranges, jtbl_fn_ends = find_qbe_jtbl_ranges(unstripped, ends, allowlist_key=stripped)
    dis_errs, _, insn_count = check_disassembly_file(
        unstripped,
        ends=ends,
        allowlist_key=stripped,
        jtbl_ranges=jtbl_ranges,
        jtbl_fn_ends=jtbl_fn_ends,
        redisassemble_fn=lambda s, e: redisassemble_range(unstripped, s, e),
    )
    errors.extend(dis_errs)
    return errors, insn_count


def check_path(path):
    if not os.path.isfile(path):
        return [f"{path}: file not found"], 0
    errors = []
    expected_members = None
    if path.endswith(".a"):
        raw_members = run_tool(["ar", "-t", path]).splitlines()
        expected_members = [m for m in raw_members if m and m not in ("/", "//")]
        if not expected_members:
            return [f"{path}: empty archive"], 0
    notes_out = run_tool(["readelf", "-n", path])
    errors.extend(check_readelf_notes(path, notes_out))
    ends = symbol_ends(path)
    jtbl_ranges, jtbl_fn_ends = ([], {}) if expected_members is not None else find_qbe_jtbl_ranges(path, ends)
    dis_errs, _, insn_count = check_disassembly_file(
        path,
        expected_members=expected_members,
        ends=ends,
        jtbl_ranges=jtbl_ranges,
        jtbl_fn_ends=jtbl_fn_ends,
        redisassemble_fn=lambda s, e: redisassemble_range(path, s, e),
    )
    errors.extend(dis_errs)
    return errors, insn_count


def self_test():
    def expect_ok(label, fn):
        errs = fn()
        if errs:
            raise AssertionError(f"self-test {label} expected PASS, got errors: {errs}")

    def expect_fail(label, fn, needle):
        errs = fn()
        if not errs or not any(needle in e for e in errs):
            raise AssertionError(f"self-test {label} expected error containing {needle!r}, got: {errs}")

    clean_obj = """
t_base.o:     file format elf64-x86-64

Disassembly of section .text.f_base:

0000000000000000 <f_base>:
   0:\tf3 0f 6f 07          \tmovdqu (%rdi),%xmm0
   4:\t66 0f 70 c9 00       \tpshufd $0x0,%xmm1,%xmm1
   9:\t66 0f 74 c1          \tpcmpeqb %xmm1,%xmm0
   d:\t66 0f d7 c0          \tpmovmskb %xmm0,%eax
  11:\t66 0f 55 c1          \tandnpd %xmm1,%xmm0
  15:\t0f 55 c1             \tandnps %xmm1,%xmm0
  18:\t66 0f c5 c0 01       \tpextrw $0x1,%xmm0,%eax
  1d:\t66 0f c4 c0 01       \tpinsrw $0x1,%eax,%xmm0
  22:\tf0 48 0f b1 0f       \tlock cmpxchg %rcx,(%rdi)
  27:\tf3 48 0f bc c7       \ttzcnt  %rdi,%rax
  2c:\t0f 1f 84 00 00 00 00 \tnopl   0x0(%rax,%rax,1)
  33:\t00
  34:\tc3                   \tret
"""
    expect_ok("clean baseline sse2", lambda: check_disassembly("std-c-obj/amd64_sysv/fs.o", clean_obj)[0])
    expect_ok("empty readelf notes", lambda: check_readelf_notes("pion_simd_bytes.o", ""))
    expect_ok(
        "readelf baseline needed + v3 used",
        lambda: check_readelf_notes(
            "bin/pionc",
            "      Properties: x86 ISA needed: x86-64-baseline\n"
            "      Properties: x86 ISA used: x86-64-baseline, x86-64-v3\n",
        ),
    )
    expect_fail(
        "readelf v3 needed",
        lambda: check_readelf_notes(
            "bin/pionc",
            "      Properties: x86 ISA needed: x86-64-baseline, x86-64-v3\n",
        ),
        "x86-64-v3",
    )
    expect_fail(
        "readelf executable v3 hint",
        lambda: check_readelf_notes(
            "bin/pionc",
            "      Properties: x86 ISA needed: x86-64-v3\n",
        ),
        "Scrt1.o",
    )
    member_v2_errs = check_readelf_notes(
        "lib/libpionrt.a",
        "File: lib/libpionrt.a(pion_rt.o)\n"
        "      Properties: x86 ISA needed: x86-64-v2\n",
    )
    assert member_v2_errs and "lib/libpionrt.a(pion_rt.o)" in member_v2_errs[0] and "Scrt1.o" not in member_v2_errs[0], (
        f"unexpected archive member note error: {member_v2_errs}"
    )

    simd_archive_ok = """In archive libpionrt_simd.a:

pion_simd_bytes.o:     file format elf64-x86-64

Disassembly of section .text.pion_sb_find1_avx2:

0000000000000000 <pion_sb_find1_avx2>:
   0:\tc4 e2 7d 78 c0       \tvpbroadcastb %xmm0,%ymm0
   5:\tc5 fd 74 07          \tvpcmpeqb (%rdi),%ymm0,%ymm0
   9:\tc5 fd d7 c0          \tvpmovmskb %ymm0,%eax
   d:\tc5 f8 77             \tvzeroupper
  10:\tc3                   \tret

Disassembly of section .text.pion_sb_find1_avx2.constprop.0:

0000000000000000 <pion_sb_find1_avx2.constprop.0>:
   0:\tc4 e2 7d 78 c0       \tvpbroadcastb %xmm0,%ymm0
   5:\tc3                   \tret

Disassembly of section .text.pion_sb_ones_popcnt:

0000000000000000 <pion_sb_ones_popcnt>:
   0:\tf3 48 0f b8 c7       \tpopcnt %rdi,%rax
   5:\tc3                   \tret

Disassembly of section .text.pion_sb_find_as2:

0000000000000000 <pion_sb_find_as2>:
   0:\tf3 0f 6f 07          \tmovdqu (%rdi),%xmm0
   4:\t66 0f d7 c0          \tpmovmskb %xmm0,%eax
   8:\tc3                   \tret

pion_simd_crc32.o:     file format elf64-x86-64

Disassembly of section .text.crc_blocks:

0000000000000000 <crc_blocks>:
   0:\t66 0f 3a 44 c1 00    \tpclmulqdq $0x0,%xmm1,%xmm0
   6:\tc3                   \tret

pion_simd_crc32c.o:     file format elf64-x86-64

Disassembly of section .text.crc32c_hw:

0000000000000000 <crc32c_hw>:
   0:\tf2 48 0f 38 f1 c7    \tcrc32q %rdi,%rax
   6:\tc3                   \tret
"""
    expect_ok(
        "simd archive allowlisted dispatch",
        lambda: check_disassembly(
            "lib/libpionrt_simd.a",
            simd_archive_ok,
            expected_members=["pion_simd_bytes.o", "pion_simd_crc32.o", "pion_simd_crc32c.o"],
        )[0],
    )

    bad_as2 = """
pion_simd_bytes.o:     file format elf64-x86-64

Disassembly of section .text.pion_sb_find_as2:

0000000000000000 <pion_sb_find_as2>:
   0:\tc4 e2 79 78 ed       \tvpbroadcastb %xmm5,%xmm5
   5:\tc3                   \tret
"""
    expect_fail(
        "vpbroadcastb leaked into pion_sb_find_as2",
        lambda: check_disassembly(
            "lib/libpionrt_simd.a", bad_as2, expected_members=["pion_simd_bytes.o"]
        )[0],
        "pion_sb_find_as2: VEX/EVEX prefix 0xc4 (vpbroadcastb)",
    )

    bad_insn_cases = [
        ("lzcnt in std-c-obj", "   0:\tf3 48 0f bd c7       \tlzcnt  %rdi,%rax", "lzcnt"),
        ("popcnt in std-c-obj", "   0:\tf3 48 0f b8 c7       \tpopcnt %rdi,%rax", "popcnt"),
        ("non-rep-bsf tzcnt", "   0:\t0f bc c7             \ttzcnt  %edi,%eax", "tzcnt"),
        ("andn in std-c-obj", "   0:\tc4 e2 f0 f2 c2       \tandn   %rdx,%rcx,%rax", "0xc4"),
        ("unknown vex insn", "   0:\tc4 e2 79 99 c0       \tvfuture %xmm0,%xmm0", "0xc4"),
        ("evex prefix", "   0:\t62 f1 7d 48 ef c0    \tvpxorq %zmm0,%zmm0,%zmm0", "0x62"),
        ("ssse3 pshufb", "   0:\t66 0f 38 00 c1       \tpshufb %xmm1,%xmm0", "pshufb"),
        ("sse4.1 pmulld", "   0:\t66 0f 38 40 c1       \tpmulld %xmm1,%xmm0", "pmulld"),
        ("sse4.1 pinsrb", "   0:\t66 0f 3a 20 c0 00    \tpinsrb $0x0,%eax,%xmm0", "pinsrb"),
        ("sse4.1 pextrd", "   0:\t66 0f 3a 16 c0 00    \tpextrd $0x0,%xmm0,%eax", "pextrd"),
        ("sse4.2 crc32", "   0:\tf2 0f 38 f1 c7       \tcrc32  %edi,%eax", "crc32"),
        ("cmpxchg16b", "   0:\tf0 48 0f c7 0f       \tlock cmpxchg16b (%rdi)", "cmpxchg16b"),
        ("legacy prefix before vex", "   0:\t66 c4 e2 79 78 ed    \tvpbroadcastb %xmm5,%xmm5", "0xc4"),
        ("ymm operand without vex byte", "   0:\t0f 28 c1             \tmovaps %ymm1,%ymm0", "vector/mask register"),
        ("bad undecodable insn", "   0:\tff ff                \t(bad)", "(bad)"),
        ("unknown 0f 38 opcode", "   0:\t66 0f 38 fe c1       \tfuture38 %xmm1,%xmm0", "0f 38"),
        ("rex unknown 0f 38 opcode", "   0:\t48 0f 38 fe c1       \tfuture38r %rcx,%rax", "0f 38"),
        ("unknown 0f 3a opcode", "   0:\t66 0f 3a fe c1 00    \tfuture3a $0x0,%xmm1,%xmm0", "0f 3a"),
        ("real pclmullqlqdq", "   0:\t66 0f 3a 44 c1 00    \tpclmullqlqdq %xmm1,%xmm0", "pclmullqlqdq"),
        ("real pclmulhqhqdq", "  10:\t66 0f 3a 44 c1 11    \tpclmulhqhqdq %xmm1,%xmm0", "pclmulhqhqdq"),
        ("real pextrw mem", "  20:\t66 0f 3a 15 07 01    \tpextrw $0x1,%xmm0,(%rdi)", "pextrw"),
        ("mnemonic pextrw mem", "  20:\t66 0f c5 07 01       \tpextrw $0x1,%xmm0,(%rdi)", "pextrw"),
        ("real fisttpll", "  3a:\tdd 4c 24 f8          \tfisttpll -0x8(%rsp)", "fisttpll"),
        ("real lahf", "  50:\t9f                   \tlahf", "lahf"),
        ("real sahf", "  51:\t9e                   \tsahf", "sahf"),
        ("gfni gf2p8mulb (66 0f 38)", "   0:\t66 0f 38 cf c1       \tgf2p8mulb %xmm1,%xmm0", "0f 38"),
        ("gfni gf2p8affineqb (66 0f 3a)", "   0:\t66 0f 3a cf c1 00    \tgf2p8affineqb $0x0,%xmm1,%xmm0", "0f 3a"),
        ("adx adcx (66 0f 38)", "   0:\t66 0f 38 f6 c1       \tadcx   %ecx,%eax", "0f 38"),
        ("movdir64b (66 0f 38)", "   0:\t66 0f 38 f8 07       \tmovdir64b (%rdi),%rax", "0f 38"),
        ("enqcmd (f2 0f 38)", "   0:\tf2 0f 38 f8 07       \tenqcmd (%rdi),%rax", "0f 38"),
        ("adx adox (f3 0f 38)", "   0:\tf3 0f 38 f6 c1       \tadox   %ecx,%eax", "0f 38"),
        ("seg prefix 2e 0f 38", "   0:\t2e 0f 38 fe c1       \tfuture38 %xmm1,%xmm0", "0f 38"),
        ("sse4.2 pcmpestrmq (66 48 0f 3a)", "   0:\t66 48 0f 3a 60 c1 00 \tpcmpestrmq $0x0,%xmm1,%xmm0", "0f 3a"),
        ("legacy 66 before vex c4 unknown", "   0:\t66 c4 e2 79 99 c0    \tfuturevex %xmm0,%xmm0", "0xc4"),
    ]
    for label, insn_line, want in bad_insn_cases:
        dis = (
            "std-c-obj/amd64_sysv/fs.o:     file format elf64-x86-64\n\n"
            "Disassembly of section .text:\n\n"
            "0000000000000000 <foo>:\n"
            f"{insn_line}\n"
            "  10:\tc3                   \tret\n"
        )
        expect_fail(label, lambda d=dis: check_disassembly("std-c-obj/amd64_sysv/fs.o", d)[0], want)

    # No allowlist in std-c-obj, qbe, or libpionrt.a even for an *_avx2 name or crc_blocks.
    sneaky_avx2 = """
out/qbe:     file format elf64-x86-64

Disassembly of section .text:

0000000000000000 <pion_sb_find1_avx2>:
   0:\tc4 e2 79 78 ed       \tvpbroadcastb %xmm5,%xmm5
   5:\tc3                   \tret
"""
    expect_fail("qbe has empty allowlist", lambda: check_disassembly("out/qbe", sneaky_avx2)[0], "pion_sb_find1_avx2")
    expect_fail(
        "std-c-obj has empty allowlist",
        lambda: check_disassembly("lib/std-c-obj/amd64_sysv/x.o", sneaky_avx2)[0],
        "pion_sb_find1_avx2",
    )
    expect_fail(
        "helper suffix not allowlisted",
        lambda: check_disassembly(
            "lib/libpionrt_simd.a",
            "pion_simd_bytes.o:     file format elf64-x86-64\n"
            "Disassembly of section .text:\n"
            "0000000000000000 <pion_sb_find1_avx2_helper>:\n"
            "   0:\tc4 e2 79 78 ed       \tvpbroadcastb %xmm5,%xmm5\n",
            expected_members=["pion_simd_bytes.o"],
        )[0],
        "pion_sb_find1_avx2_helper",
    )
    expect_fail(
        "crc_blocks not allowed in pion_rt.o",
        lambda: check_disassembly(
            "lib/libpionrt.a",
            "pion_rt.o:     file format elf64-x86-64\n"
            "Disassembly of section .text:\n"
            "0000000000000000 <crc_blocks>:\n"
            "   0:\t66 0f 3a 44 c1 00    \tpclmulqdq $0x0,%xmm1,%xmm0\n",
            expected_members=["pion_rt.o"],
        )[0],
        "crc_blocks",
    )
    expect_ok(
        "shani allowed in pionc_linux",
        lambda: check_disassembly(
            "out/pionc_linux",
            "out/pionc_linux:     file format elf64-x86-64\n"
            "Disassembly of section .text:\n"
            "0000000000000000 <pion_cli_sha256_blocks_shani>:\n"
            "   0:\t0f 38 cd c1          \tsha256rnds2 %xmm0,%xmm1,%xmm0\n",
        )[0],
    )
    overflow_standalone = (
        "out/pionc_linux:     file format elf64-x86-64\n"
        "Disassembly of section .text:\n"
        "0000000000001000 <pion_dot_i8_avx2>:\n"
        "1000:\tc4 e2 7d 78 c0       \tvpbroadcastb %xmm0,%ymm0\n"
        "1005:\tc3                   \tret\n"
        "1006:\tc4 e2 79 78 ed       \tvpbroadcastb %xmm5,%xmm5\n"
        "100b:\tc3                   \tret\n"
    )
    expect_fail(
        "standalone st_size boundary catches trailing fallback",
        lambda: check_disassembly(
            "out/pionc_linux",
            overflow_standalone,
            ends={(None, "pion_dot_i8_avx2", 0x1000): 0x1006},
        )[0],
        "code behind pion_dot_i8_avx2",
    )
    overflow_member = (
        "pion_simd.o:     file format elf64-x86-64\n"
        "Disassembly of section .text:\n"
        "0000000000000000 <pion_dot_i8_avx2>:\n"
        "   0:\tc4 e2 7d 78 c0       \tvpbroadcastb %xmm0,%ymm0\n"
        "   5:\tc3                   \tret\n"
        "   6:\tc4 e2 79 78 ed       \tvpbroadcastb %xmm5,%xmm5\n"
        "   b:\tc3                   \tret\n"
    )
    expect_fail(
        "archive member st_size boundary catches trailing fallback",
        lambda: check_disassembly(
            "lib/libpionrt_simd.a",
            overflow_member,
            expected_members=["pion_simd.o"],
            ends={("pion_simd.o", "pion_dot_i8_avx2", 0x0): 0x6},
        )[0],
        "vpbroadcastb",
    )
    expect_ok(
        "archive member within st_size passes",
        lambda: check_disassembly(
            "lib/libpionrt_simd.a",
            "pion_simd.o:     file format elf64-x86-64\n"
            "Disassembly of section .text:\n"
            "0000000000000000 <pion_dot_i8_avx2>:\n"
            "   0:\tc4 e2 7d 78 c0       \tvpbroadcastb %xmm0,%ymm0\n"
            "   5:\tc3                   \tret\n",
            expected_members=["pion_simd.o"],
            ends={("pion_simd.o", "pion_dot_i8_avx2", 0x0): 0x6},
        )[0],
    )
    expect_fail(
        "archive member inventory mismatch",
        lambda: check_disassembly(
            "lib/libpionrt.a",
            "pion_rt.o:     file format elf64-x86-64\n"
            "Disassembly of section .text:\n"
            "0000000000000000 <pion_rt_init>:\n"
            "   0:\tc3                   \tret\n",
            expected_members=["pion_rt.o", "pion_io.o"],
        )[0],
        "archive member mismatch",
    )
    expect_fail(
        "wrong file format",
        lambda: check_disassembly(
            "foo.o",
            "foo.o:     file format elf64-littleaarch64\n"
            "Disassembly of section .text:\n"
            "0000000000000000 <f>:\n"
            "   0:\tc0 03 5f d6          \tret\n",
        )[0],
        "elf64-littleaarch64",
    )
    expect_fail(
        "zero instructions",
        lambda: check_disassembly("foo.o", "foo.o:     file format elf64-x86-64\n")[0],
        "zero instructions",
    )

    def make_min_elf64(text_bytes, rodata_bytes=b"ok"):
        shstr = b"\0.text\0.rodata\0.shstrtab\0"
        text_off = 64
        ro_off = text_off + len(text_bytes)
        str_off = ro_off + len(rodata_bytes)
        sh_off = str_off + len(shstr)
        ehdr = bytearray(64)
        ehdr[0:4] = b"\x7fELF"
        ehdr[4] = 2  # ELFCLASS64
        ehdr[5] = 1  # ELFDATA2LSB
        ehdr[6] = 1  # EV_CURRENT
        struct.pack_into("<HHI", ehdr, 16, 3, 62, 1)  # ET_DYN, EM_X86_64, EV_CURRENT
        struct.pack_into("<Q", ehdr, 40, sh_off)
        struct.pack_into("<HHHHHH", ehdr, 52, 64, 0, 0, 64, 4, 3)
        secs = [
            struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
            struct.pack("<IIQQQQIIQQ", 1, 1, 6, 0x1000, text_off, len(text_bytes), 0, 0, 16, 0),
            struct.pack("<IIQQQQIIQQ", 7, 1, 2, 0x2000, ro_off, len(rodata_bytes), 0, 0, 1, 0),
            struct.pack("<IIQQQQIIQQ", 15, 3, 0, 0, str_off, len(shstr), 0, 0, 1, 0),
        ]
        return bytes(ehdr) + text_bytes + rodata_bytes + shstr + b"".join(secs)

    # End-to-end CLI invocation with stubbed ar / readelf / objdump.
    with tempfile.TemporaryDirectory() as td:
        bin_dir = os.path.join(td, "bin")
        os.makedirs(bin_dir)
        for tool, body in [
            ("ar", "#!/bin/sh\n[ \"${LC_ALL:-}\" = C ] || exit 9\necho pion_simd_bytes.o\n"),
            (
                "readelf",
                '#!/bin/sh\n[ "${LC_ALL:-}" = C ] || exit 9\n'
                'if [ "$1" = "-sW" ]; then cat "$MOCK_SYMS"; else cat "$MOCK_NOTES"; fi\n',
            ),
            ("objdump", '#!/bin/sh\n[ "${LC_ALL:-}" = C ] || exit 9\ncat "$MOCK_OBJDUMP"\n'),
        ]:
            p = os.path.join(bin_dir, tool)
            with open(p, "w", encoding="utf-8") as f:
                f.write(body)
            os.chmod(p, 0o755)
        fake_obj = os.path.join(td, "fs.o")
        open(fake_obj, "wb").close()
        notes = os.path.join(td, "notes.txt")
        syms = os.path.join(td, "syms.txt")
        dis = os.path.join(td, "dis.txt")
        env = dict(
            os.environ,
            PATH=bin_dir + os.pathsep + os.environ["PATH"],
            LC_ALL="en_US.UTF-8",
            MOCK_NOTES=notes,
            MOCK_SYMS=syms,
            MOCK_OBJDUMP=dis,
        )

        with open(notes, "w", encoding="utf-8") as f:
            f.write("")
        with open(syms, "w", encoding="utf-8") as f:
            f.write(
                "Symbol table '.symtab' contains 1 entries:\n"
                "     1: 0000000000001000     6 FUNC    GLOBAL DEFAULT   1 pion_dot_i8_avx2\n"
            )
        with open(dis, "w", encoding="utf-8") as f:
            f.write(clean_obj)
        r_ok = subprocess.run([sys.executable, "-S", __file__, fake_obj], env=env, capture_output=True, text=True)
        assert r_ok.returncode == 0, f"expected CLI PASS, got {r_ok.returncode}: {r_ok.stdout} {r_ok.stderr}"

        with open(dis, "w", encoding="utf-8") as f:
            f.write(bad_as2)
        r_bad = subprocess.run([sys.executable, "-S", __file__, fake_obj], env=env, capture_output=True, text=True)
        assert r_bad.returncode != 0 and "vpbroadcastb" in r_bad.stderr, (
            f"expected CLI FAIL with vpbroadcastb, got {r_bad.returncode}: {r_bad.stderr}"
        )

        # --unstripped-pair uses STRIPPED basename for allowlist and verifies section byte equality.
        pair_dir = os.path.join(td, "pkg", "bin")
        os.makedirs(pair_dir)
        stripped_p = os.path.join(pair_dir, "pionc")
        unstripped_p = os.path.join(td, "pionc_release_unstripped")
        tampered_p = os.path.join(td, "pionc_tampered")
        elf_bytes = make_min_elf64(b"\xc3\x90")
        with open(stripped_p, "wb") as f:
            f.write(elf_bytes)
        with open(unstripped_p, "wb") as f:
            f.write(elf_bytes)
        with open(tampered_p, "wb") as f:
            f.write(make_min_elf64(b"\xc3\xc3"))
        with open(dis, "w", encoding="utf-8") as f:
            f.write(
                f"{unstripped_p}:     file format elf64-x86-64\n"
                "Disassembly of section .text:\n"
                "0000000000001000 <pion_dot_i8_avx2>:\n"
                "1000:\tc4 e2 7d 78 c0       \tvpbroadcastb %xmm0,%ymm0\n"
                "1005:\tc3                   \tret\n"
            )
        r_pair_ok = subprocess.run(
            [sys.executable, "-S", __file__, "--unstripped-pair", f"{stripped_p}={unstripped_p}"],
            env=env, capture_output=True, text=True,
        )
        assert r_pair_ok.returncode == 0, f"expected pair PASS, got {r_pair_ok.returncode}: {r_pair_ok.stderr}"

        r_pair_diff = subprocess.run(
            [sys.executable, "-S", __file__, "--unstripped-pair", f"{tampered_p}={unstripped_p}"],
            env=env, capture_output=True, text=True,
        )
        assert r_pair_diff.returncode != 0 and ".text differs" in r_pair_diff.stderr, (
            f"expected section diff FAIL, got {r_pair_diff.returncode}: {r_pair_diff.stderr}"
        )

        with open(syms, "w", encoding="utf-8") as f:
            f.write("Symbol table '.dynsym' contains 0 entries:\n")
        r_pair_nosym = subprocess.run(
            [sys.executable, "-S", __file__, "--unstripped-pair", f"{stripped_p}={unstripped_p}"],
            env=env, capture_output=True, text=True,
        )
        assert r_pair_nosym.returncode != 0 and "missing .symtab" in r_pair_nosym.stderr, (
            f"expected missing .symtab FAIL, got {r_pair_nosym.returncode}: {r_pair_nosym.stderr}"
        )

        r_notes_ok = subprocess.run(
            [sys.executable, "-S", __file__, "--notes-only", stripped_p],
            env=env, capture_output=True, text=True,
        )
        assert r_notes_ok.returncode == 0, f"expected notes-only PASS, got {r_notes_ok.returncode}: {r_notes_ok.stderr}"
        with open(notes, "w", encoding="utf-8") as f:
            f.write("      Properties: x86 ISA needed: x86-64-v3\n")
        r_notes_bad = subprocess.run(
            [sys.executable, "-S", __file__, "--notes-only", stripped_p],
            env=env, capture_output=True, text=True,
        )
        assert r_notes_bad.returncode != 0 and "Scrt1.o" in r_notes_bad.stderr, (
            f"expected notes-only FAIL, got {r_notes_bad.returncode}: {r_notes_bad.stderr}"
        )

        # QBE inline .text jump-table detection: Case A (with cmpl; jae), pad, and straddled resync.
        # Layout at .text vaddr 0x1000:
        #   0x1000: 41 83 fa 02             cmpl $2, %r10d
        #   0x1004: 73 1a                   jae  0x1020
        #   0x1006: 4c 8d 1d 0b 00 00 00    leaq 0x0b(%rip), %r11   -> 0x1018
        #   0x100d: 4f 63 14 93             movslq (%r11,%r10,4),%r10
        #   0x1011: 4d 01 d3                addq %r10, %r11
        #   0x1014: 41 ff e3                jmpq *%r11
        #   0x1017: 00                      1-byte alignment pad
        #   0x1018: 08 00 00 00             entry 0 -> 0x1020
        #   0x101c: 09 00 00 00             entry 1 -> 0x1021
        #   0x1020: 49 89 dd                mov %rbx, %r13
        #   0x1023: 48 89 c3                mov %rax, %rbx
        #   0x1026: c3                      ret
        jtbl_text = bytearray([
            0x41, 0x83, 0xFA, 0x02,
            0x73, 0x1A,
            0x4C, 0x8D, 0x1D, 0x0B, 0x00, 0x00, 0x00,
            0x4F, 0x63, 0x14, 0x93,
            0x4D, 0x01, 0xD3,
            0x41, 0xFF, 0xE3,
            0x00,
            0x08, 0x00, 0x00, 0x00,
            0x09, 0x00, 0x00, 0x00,
            0x49, 0x89, 0xDD,
            0x48, 0x89, 0xC3,
            0xC3,
        ])
        jtbl_elf = os.path.join(td, "jtbl_ok.elf")
        with open(jtbl_elf, "wb") as f:
            f.write(make_min_elf64(bytes(jtbl_text)))
        jtbl_ends = {(None, "pion_fn_sw", 0x1000): 0x1000 + len(jtbl_text)}
        got_ranges, got_fn_ends = find_qbe_jtbl_ranges(jtbl_elf, jtbl_ends)
        assert got_ranges == [(0x1017, 0x1020)], f"unexpected Case A jtbl ranges: {got_ranges}"

        # Out-of-bounds entry must fail closed (no range skipped).
        bad_jtbl = bytearray(jtbl_text)
        struct.pack_into("<i", bad_jtbl, 0x18, 0x1234)
        bad_jtbl_elf = os.path.join(td, "jtbl_oob.elf")
        with open(bad_jtbl_elf, "wb") as f:
            f.write(make_min_elf64(bytes(bad_jtbl)))
        got_bad_ranges, _ = find_qbe_jtbl_ranges(bad_jtbl_elf, jtbl_ends)
        assert got_bad_ranges == [], f"expected OOB jtbl to fail closed, got: {got_bad_ranges}"

        # Case B (bounds check omitted by qbe_jtbl_bounds_proven, owner pad present):
        jtbl_b = bytearray([
            0x4C, 0x8D, 0x1D, 0x0D, 0x00, 0x00, 0x00,  # 0x1000..0x1007 -> 0x1014
            0x4F, 0x63, 0x14, 0x93,                    # 0x1007..0x100b
            0x4D, 0x01, 0xD3,                          # 0x100b..0x100e
            0x41, 0xFF, 0xE3,                          # 0x100e..0x1011
            0x00, 0x00, 0x00,                          # 0x1011..0x1014
            0x08, 0x00, 0x00, 0x00,                    # 0x1014 -> 0x101c
            0x0A, 0x00, 0x00, 0x00,                    # 0x1018 -> 0x101e
            0x49, 0x89, 0xDD,                          # 0x101c
            0xC3,                                      # 0x101f
        ])
        jtbl_b_elf = os.path.join(td, "jtbl_b.elf")
        with open(jtbl_b_elf, "wb") as f:
            f.write(make_min_elf64(bytes(jtbl_b)))
        got_b_ranges, _ = find_qbe_jtbl_ranges(jtbl_b_elf, {(None, "pion_fn_swb", 0x1000): 0x1000 + len(jtbl_b)})
        assert got_b_ranges == [(0x1011, 0x101C)], f"unexpected Case B jtbl ranges: {got_b_ranges}"

        # Straddled tbl_end: main objdump decodes misaligned fisttpll past 0x1020; resync fixes it.
        straddled_dis = (
            f"{jtbl_elf}:     file format elf64-x86-64\n"
            "Disassembly of section .text:\n"
            "0000000000001000 <pion_fn_sw>:\n"
            "1000:\t41 83 fa 02          \tcmp    $0x2,%r10d\n"
            "1004:\t73 1a                \tjae    1020 <pion_fn_sw+0x20>\n"
            "1006:\t4c 8d 1d 0b 00 00 00 \tlea    0xb(%rip),%r11\n"
            "100d:\t4f 63 14 93          \tmovslq (%r11,%r10,4),%r10\n"
            "1011:\t4d 01 d3             \tadd    %r10,%r11\n"
            "1014:\t41 ff e3             \tjmp    *%r11\n"
            "1017:\t00 08                \tadd    %cl,(%rax)\n"
            "1019:\t00 00                \tadd    %al,(%rax)\n"
            "101b:\t00 09                \tadd    %cl,(%rcx)\n"
            "101d:\t00 00                \tadd    %al,(%rax)\n"
            "101f:\t00 49 89             \tadd    %cl,-0x77(%rcx)\n"
            "1022:\tdd 48 89             \tfisttpll -0x77(%rax)\n"
            "1025:\tc3                   \tret\n"
            "1026:\tc3                   \tret\n"
        )
        resync_clean = [
            "1020:\t49 89 dd             \tmov    %rbx,%r13",
            "1023:\t48 89 c3             \tmov    %rax,%rbx",
            "1026:\tc3                   \tret",
        ]
        expect_ok(
            "qbe jtbl straddled tbl_end resync clears false fisttpll",
            lambda: check_disassembly(
                jtbl_elf, straddled_dis, ends=jtbl_ends,
                jtbl_ranges=got_ranges, jtbl_fn_ends=got_fn_ends,
                redisassemble_fn=lambda _s, _e: resync_clean,
            )[0],
        )
        resync_real_bad = [
            "1020:\tdd 4c 24 f8          \tfisttpll -0x8(%rsp)",
            "1024:\t90                   \tnop",
            "1026:\tc3                   \tret",
        ]
        expect_fail(
            "qbe jtbl straddled tbl_end resync catches real fisttpll at tbl_end",
            lambda: check_disassembly(
                jtbl_elf, straddled_dis, ends=jtbl_ends,
                jtbl_ranges=got_ranges, jtbl_fn_ends=got_fn_ends,
                redisassemble_fn=lambda _s, _e: resync_real_bad,
            )[0],
            "fisttpll",
        )
        expect_fail(
            "real bad insn after tbl_end still fails",
            lambda: check_disassembly(
                jtbl_elf,
                straddled_dis.replace("1026:\tc3                   \tret", "1026:\tff ff                \t(bad)"),
                ends=jtbl_ends,
                jtbl_ranges=got_ranges,
                jtbl_fn_ends=got_fn_ends,
                redisassemble_fn=lambda _s, _e: resync_clean,
            )[0],
            "(bad)",
        )

        # (P1-1a) Continuation line at addr == skip_end (from >=8B straddled insn at skip_end - 7) must trigger resync.
        cont_at_end_dis = (
            f"{jtbl_elf}:     file format elf64-x86-64\n"
            "Disassembly of section .text:\n"
            "0000000000001000 <pion_fn_sw>:\n"
            "1019:\t00 00 00 00 00 00 00 \tadd    %al,(%rax)\n"
            "1020:\t49\n"
            "1021:\t89 dd                \tmov    %ebx,%ebp\n"
            "1023:\t48 89 c3             \tmov    %rax,%rbx\n"
            "1026:\tc3                   \tret\n"
        )
        redis_cont_bad = [
            "1020:\tc4 e2 79 78 ed       \tvpbroadcastb %xmm5,%xmm5",
            "1025:\t90                   \tnop",
            "1026:\tc3                   \tret",
        ]
        expect_fail(
            "qbe jtbl continuation line at skip_end triggers resync",
            lambda: check_disassembly(
                jtbl_elf, cont_at_end_dis, ends=jtbl_ends,
                jtbl_ranges=got_ranges, jtbl_fn_ends=got_fn_ends,
                redisassemble_fn=lambda _s, _e: redis_cont_bad,
            )[0],
            "vpbroadcastb",
        )

        # (P1-1b) Continuation line in redis_lines must not match gap_addrs and swallow a later vpbroadcastb.
        gap_cont_dis = (
            f"{jtbl_elf}:     file format elf64-x86-64\n"
            "Disassembly of section .text:\n"
            "0000000000001000 <pion_fn_sw>:\n"
            "101f:\t00 49 89             \tadd    %cl,-0x77(%rcx)\n"
            "1022:\t48 89 c3             \tmov    %rax,%rbx\n"
            "1025:\t90                   \tnop\n"
            "1026:\tc3                   \tret\n"
        )
        redis_with_cont = [
            "1020:\t48 b8 01 02 03 04 05 \tmovabs $0x07060504030201,%rax",
            "1022:\t06 07",
            "1024:\tc4 e2 79 78 ed       \tvpbroadcastb %xmm5,%xmm5",
        ]
        expect_fail(
            "qbe jtbl redis continuation line does not falsely resync",
            lambda: check_disassembly(
                jtbl_elf, gap_cont_dis, ends=jtbl_ends,
                jtbl_ranges=got_ranges, jtbl_fn_ends=got_fn_ends,
                redisassemble_fn=lambda _s, _e: redis_with_cont,
            )[0],
            "vpbroadcastb",
        )

        # (P1-1c) Straddled jump table reaching SYMBOL_RE / SECTION_RE / FILE_HDR_RE / EOF flushes [skip_end, limit).
        for bname, tail in [
            ("symbol", "0000000000001027 <next_fn>:\n1027:\tc3                   \tret\n"),
            ("section", "Disassembly of section .text.other:\n1027:\tc3                   \tret\n"),
            ("file header", f"{jtbl_elf}:     file format elf64-x86-64\n1027:\tc3                   \tret\n"),
            ("eof", ""),
        ]:
            b_dis = (
                f"{jtbl_elf}:     file format elf64-x86-64\n"
                "Disassembly of section .text:\n"
                "0000000000001000 <pion_fn_sw>:\n"
                "101c:\t09 00 00 00          \tor     %eax,(%rax)\n"
                f"{tail}"
            )
            expect_fail(
                f"qbe jtbl flush at {bname} catches tail vpbroadcastb",
                lambda d=b_dis: check_disassembly(
                    jtbl_elf, d, ends=jtbl_ends,
                    jtbl_ranges=got_ranges, jtbl_fn_ends=got_fn_ends,
                    redisassemble_fn=lambda _s, _e: redis_cont_bad,
                )[0],
                "vpbroadcastb",
            )

        # (P1-1d) skip_end == fn_end must never invoke redisassemble_fn(X, X).
        at_end_calls = []
        at_end_range = [(0x1017, 0x1020)]
        at_end_fn_ends = {(0x1017, 0x1020): 0x1020}
        at_end_dis = (
            f"{jtbl_elf}:     file format elf64-x86-64\n"
            "Disassembly of section .text:\n"
            "0000000000001000 <pion_fn_sw>:\n"
            "101c:\t09 00 00 00          \tor     %eax,(%rax)\n"
            "1022:\tc3                   \tret\n"
            "0000000000001024 <next_fn>:\n"
            "1024:\tc3                   \tret\n"
        )
        expect_ok(
            "qbe jtbl skip_end == fn_end skips empty redisassemble",
            lambda: check_disassembly(
                jtbl_elf, at_end_dis, ends={(None, "pion_fn_sw", 0x1000): 0x1020},
                jtbl_ranges=at_end_range, jtbl_fn_ends=at_end_fn_ends,
                redisassemble_fn=lambda s, e: at_end_calls.append((s, e)) or [],
            )[0],
        )
        assert at_end_calls == [], f"expected no redisassemble call when skip_end == fn_end, got {at_end_calls}"

        # (P2-1) RWX (SHF_ALLOC | SHF_WRITE | SHF_EXECINSTR) sections are included in pair equality.
        def make_min_elf64_rwx(rwx_bytes):
            shstr = b"\0.text\0.rwx\0.shstrtab\0"
            t_off = 64
            r_off = t_off + 2
            str_off = r_off + len(rwx_bytes)
            sh_off = str_off + len(shstr)
            ehdr = bytearray(64)
            ehdr[0:4] = b"\x7fELF"
            ehdr[4] = 2
            ehdr[5] = 1
            ehdr[6] = 1
            struct.pack_into("<HHI", ehdr, 16, 3, 62, 1)
            struct.pack_into("<Q", ehdr, 40, sh_off)
            struct.pack_into("<HHHHHH", ehdr, 52, 64, 0, 0, 64, 4, 3)
            secs = [
                struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
                struct.pack("<IIQQQQIIQQ", 1, 1, 6, 0x1000, t_off, 2, 0, 0, 16, 0),
                struct.pack("<IIQQQQIIQQ", 7, 1, 7, 0x2000, r_off, len(rwx_bytes), 0, 0, 16, 0),
                struct.pack("<IIQQQQIIQQ", 12, 3, 0, 0, str_off, len(shstr), 0, 0, 1, 0),
            ]
            return bytes(ehdr) + b"\xc3\x90" + rwx_bytes + shstr + b"".join(secs)

        rwx_a = os.path.join(td, "rwx_a.elf")
        rwx_b = os.path.join(td, "rwx_b.elf")
        with open(rwx_a, "wb") as f:
            f.write(make_min_elf64_rwx(b"\x90\xc3"))
        with open(rwx_b, "wb") as f:
            f.write(make_min_elf64_rwx(b"\xcc\xc3"))
        expect_fail(
            "pair check catches RWX section diff",
            lambda: compare_stripped_pair(rwx_a, rwx_b),
            "section .rwx differs",
        )

        # (P2-2) Three-range chained overlap (A, B, C) drops the entire cluster while keeping disjoint D.
        chained = drop_overlapping_ranges([(0x1000, 0x1010), (0x1008, 0x1018), (0x1014, 0x1020), (0x1030, 0x1040)])
        assert chained == [(0x1030, 0x1040)], f"expected chained overlap cluster dropped, got {chained}"

    # Fast-path parity against reference check_disassembly (edges + uppercase + straddled jtbl + >64 KiB).
    # Put every bad_insn_cases entry in its own clean symbol so the regex fast path handles it without body fallback.
    fp_case_lines = []
    fp_case_expects = []
    for ci, (label, insn_line, want) in enumerate(bad_insn_cases):
        sym = f"fp_case_{ci}"
        base_addr = 0x10000 + ci * 0x20
        fp_case_lines.extend([
            f"{base_addr:016x} <{sym}>:",
            f" {base_addr:x}:{insn_line.split(':', 1)[1]}",
            f" {base_addr + 0x10:x}:\tc3                   \tret",
        ])
        fp_case_expects.append((sym, label, want))
    pad_lines = [f"    {0x2000 + i * 3:x}:\t48 89 e5             \tmov    %rsp,%rbp" for i in range(1500)]
    stream_mock = "\n".join([
        "pion_simd_bytes.o:     file format elf64-x86-64",
        "",
        "Disassembly of section .text:",
        "",
        "0000000000001000 <ok_fn>:",
        "    1000:\t48 89 e5             \tmov    %rsp,%rbp",
        "    1003:\t48 8b 05 11 22 33 44 \tmov    0x44332211(%rip),%rax        # 4433321b <sym_%ymm0>",
        "    100a:\tf3 0f bc c0          \ttzcnt  %eax,%eax",
        "    100e:\t66 48 0F 3A 0f c0 01 \tpalignr $0x1,%xmm0,%xmm0",
        "    1015:\tc5 f8 77             \tvzeroupper",
        "    1018:\t66 0f c5 00 01       \tpextrw $0x1,%xmm0,(%rax)",
        "    101d:\t0f 0b                \t(bad)",
        "    101f:\t0f 10 c1             \tmovups %ymm1,%xmm0",
        "    1022:\t66 2e 0f 1f 84 00 00 \tcs nopw 0x0(%rax,%rax,1)",
        "    1029:\t00 00 00",
        "    102c:\t48 89 e5             \tMov    %rsp,%rbp",
        "    102d:\t90                   \t",
        "0000000000001030 <pion_sb_find1_avx2>:",
        "    1030:\tc5 f8 77             \tvzeroupper",
        "    1033:\tc5 f8 77             \tvzeroupper",
        "0000000000001040 <jtbl_fn>:",
        "    1040:\t41 ff e3             \tjmp    *%r11",
        "    1043:\t00 00 00 00          \tadd    %al,(%rax)",
        "    1047:\t90 90 90 90          \tnop",
        "    104b:\tdd 0d 00 00 00 00    \tfisttpll 0x0(%rip)",
        "    1051:\t48 89 e5             \tmov    %rsp,%rbp",
        "    1054:\t66 90                \tdata16 nop",
        "0000000000002000 <pad_fn>:",
        *pad_lines,
        *fp_case_lines,
        "0000000000020000 <high_addr_fn>:",
        "1000000000000000:\tc5 f8 77             \tvzeroupper",
        "    20003:\tc3                   \tret",
        "",
    ]) + "\n"
    assert len(stream_mock.encode("ascii")) >= 65536, "fast-path parity input must be >= 64 KiB"
    s_ends = {(None, "pion_sb_find1_avx2", 0x1030): 0x1033}
    s_ranges = [(0x1043, 0x104c)]
    s_fn_ends = {(0x1043, 0x104c): 0x1058}
    s_redis = lambda st, en: [
        "    104c:\tdd 0d 00 00 00 00    \tfisttpll 0x0(%rip)",
        "    1051:\t48 89 e5             \tmov    %rsp,%rbp",
    ]
    s_ref = check_disassembly("pion_simd_bytes.o", stream_mock, ends=s_ends, jtbl_ranges=s_ranges, jtbl_fn_ends=s_fn_ends, redisassemble_fn=s_redis)
    with tempfile.TemporaryDirectory() as td:
        s_data = os.path.join(td, "mock.txt")
        s_od = os.path.join(td, "objdump")
        with open(s_data, "w") as f:
            f.write(stream_mock)
        with open(s_od, "w") as f:
            f.write(f"#!/bin/sh\ncat {s_data!r}\n")
        os.chmod(s_od, 0o755)
        old_p = os.environ["PATH"]
        os.environ["PATH"] = td + os.pathsep + old_p
        try:
            s_got = check_disassembly_file("pion_simd_bytes.o", ends=s_ends, jtbl_ranges=s_ranges, jtbl_fn_ends=s_fn_ends, redisassemble_fn=s_redis)
        finally:
            os.environ["PATH"] = old_p
    assert s_ref == s_got, f"fast-path parity mismatch:\nref={s_ref}\ngot={s_got}"
    for sym, label, want in fp_case_expects:
        if not any(f"{sym}:" in e and want in e for e in s_got[0]):
            raise AssertionError(f"fast-path missed expected error for {label} ({sym}, want {want!r}): {s_got[0]}")
    if not any("high_addr_fn:" in e and "0xc5" in e for e in s_got[0]):
        raise AssertionError(f"fast-path missed unindented high-address line error: {s_got[0]}")

    # --no-show-raw-insn fast path: clean baseline passes, unknown/vector/allowlisted
    # symbols fall back to raw-byte objdump -d checking.
    nsri_clean_lines = [
        "nsri.elf:     file format elf64-x86-64",
        "",
        "Disassembly of section .text:",
        "",
        "0000000000001000 <ok_fn>:",
        *[f"    {0x1000 + i * 3:x}:\tmov    %rsp,%rbp" for i in range(2500)],
        "0000000000005000 <bad_gfni>:",
        "    5000:\tgf2p8mulb %xmm1,%xmm0",
        "    5005:\tret",
        "0000000000005010 <bad_vec>:",
        "    5010:\tmovups %ymm1,%xmm0",
        "    5014:\tret",
        "0000000000005020 <end_fn>:",
        "    5020:\tret",
        "",
    ]
    nsri_raw_mock = "\n".join([
        "nsri.elf:     file format elf64-x86-64",
        "Disassembly of section .text:",
        "0000000000005000 <bad_gfni>:",
        "    5000:\t66 0f 38 cf c1       \tgf2p8mulb %xmm1,%xmm0",
        "    5005:\tc3                   \tret",
        "0000000000005010 <bad_vec>:",
        "    5010:\t0f 10 c1             \tmovups %ymm1,%xmm0",
        "    5014:\tc3                   \tret",
    ]) + "\n"
    nsri_bytes = ("\n".join(nsri_clean_lines) + "\n").encode("ascii")
    assert len(nsri_bytes) >= 65536
    with tempfile.TemporaryDirectory() as td:
        ns_data = os.path.join(td, "nsri.txt")
        ns_raw = os.path.join(td, "raw.txt")
        ns_od = os.path.join(td, "objdump")
        with open(ns_data, "wb") as f:
            f.write(nsri_bytes)
        with open(ns_raw, "w") as f:
            f.write(nsri_raw_mock)
        with open(ns_od, "w") as f:
            f.write(f"#!/bin/sh\ncase \" $* \" in *\" --no-show-raw-insn \"*) cat {ns_data!r} ;; *) cat {ns_raw!r} ;; esac\n")
        os.chmod(ns_od, 0o755)
        old_p = os.environ["PATH"]
        os.environ["PATH"] = td + os.pathsep + old_p
        try:
            ns_errs, _, ns_cnt = check_disassembly_file(
                "nsri.elf",
                ends={(None, "bad_gfni", 0x5000): 0x5010, (None, "bad_vec", 0x5010): 0x5020, (None, "end_fn", 0x5020): 0x5021},
            )
        finally:
            os.environ["PATH"] = old_p
    assert ns_cnt == 2505, f"nsri insn_count mismatch: {ns_cnt}"
    assert any("bad_gfni:" in e and "0f 38" in e for e in ns_errs), ns_errs
    assert any("bad_vec:" in e and "vector/mask register" in e for e in ns_errs), ns_errs

    # Regression test: many scattered fallback ranges in _check_nsri_disassembly
    # coalesce into <= 4 objdump spans while keeping exact insn_count (no gap
    # double-counting) and catching violations in start/middle/end fallback symbols.
    coal = _coalesce_ranges([(0x1000 + i * 0x100, 0x1020 + i * 0x100) for i in range(12)], max_ranges=4)
    assert len(coal) == 4, f"expected 4 coalesced ranges, got {coal}"
    assert coal[0][0] == 0x1000 and coal[-1][1] == 0x1b20, f"unexpected coalesced bounds: {coal}"
    # Large gaps split at the 3 largest gaps.
    coal_gap = _coalesce_ranges([(0x0, 0x10), (0x20, 0x30), (0x1000, 0x1010), (0x1020, 0x1030), (0x5000, 0x5010), (0x9000, 0x9010)], max_ranges=4)
    assert coal_gap == [(0x0, 0x30), (0x1000, 0x1030), (0x5000, 0x5010), (0x9000, 0x9010)], coal_gap

    def run_multi_fallback(inject_bad):
        nsri_l = ["multi.elf:     file format elf64-x86-64", "", "Disassembly of section .text:", ""]
        raw_entries = []
        ends_m = {}
        expected_insns = 0
        for i in range(12):
            fb_a = 0x10000 + i * 0x400
            gap_a = fb_a + 0x100
            sym_fb = f"fb_{i}"
            sym_gap = f"gap_{i}"
            ends_m[(None, sym_fb, fb_a)] = gap_a
            ends_m[(None, sym_gap, gap_a)] = fb_a + 0x400
            is_bad = inject_bad and i in (0, 5, 11)
            mnem_fb = "gf2p8mulb %xmm1,%xmm0" if is_bad else "pextrw $0x1,%xmm0,%eax"
            raw_fb = "66 0f 38 cf c1       " if is_bad else "66 0f c5 c0 01       "
            nsri_l += [
                f"{fb_a:016x} <{sym_fb}>:",
                f"   {fb_a:x}:\t{mnem_fb}",
                f"   {fb_a + 6:x}:\tret",
                f"{gap_a:016x} <{sym_gap}>:",
                f"   {gap_a:x}:\tmov    %rsp,%rbp",
                f"   {gap_a + 3:x}:\tret",
            ]
            raw_entries.append((fb_a, f"{fb_a:016x} <{sym_fb}>:\n   {fb_a:x}:\t{raw_fb}\t{mnem_fb}\n   {fb_a + 6:x}:\tc3                   \tret\n"))
            raw_entries.append((gap_a, f"{gap_a:016x} <{sym_gap}>:\n   {gap_a:x}:\t48 89 e5             \tmov    %rsp,%rbp\n   {gap_a + 3:x}:\tc3                   \tret\n"))
            expected_insns += 4
        nsri_buf = ("\n".join(nsri_l) + "\n").encode("ascii")
        with tempfile.TemporaryDirectory() as td:
            log_p = os.path.join(td, "calls.log")
            tbl_p = os.path.join(td, "raw_tbl.json")
            od_p = os.path.join(td, "objdump")
            with open(tbl_p, "w", encoding="utf-8") as f:
                json.dump(raw_entries, f)
            with open(od_p, "w", encoding="utf-8") as f:
                f.write(
                    f"#!{sys.executable} -S\n"
                    "import json, sys\n"
                    f"open({log_p!r}, 'a').write(' '.join(sys.argv[1:]) + '\\n')\n"
                    "st = int(next(a.split('=')[1] for a in sys.argv[1:] if a.startswith('--start-address=')), 16)\n"
                    "en = int(next(a.split('=')[1] for a in sys.argv[1:] if a.startswith('--stop-address=')), 16)\n"
                    f"rows = json.load(open({tbl_p!r}))\n"
                    "out = ['multi.elf:     file format elf64-x86-64', 'Disassembly of section .text:']\n"
                    "for addr, blk in rows:\n"
                    "    if st <= addr < en:\n"
                    "        out.append(blk.rstrip('\\n'))\n"
                    "sys.stdout.write('\\n'.join(out) + '\\n')\n"
                )
            os.chmod(od_p, 0o755)
            old_p = os.environ["PATH"]
            os.environ["PATH"] = td + os.pathsep + old_p
            try:
                errs_m, _, cnt_m = _check_nsri_disassembly(
                    "multi.elf", nsri_buf, ends=ends_m, allow_small=True, check_full_nsri=False
                )
            finally:
                os.environ["PATH"] = old_p
            calls = open(log_p, "r", encoding="utf-8").read().splitlines()
        assert len(calls) <= 4, f"expected <= 4 coalesced fallback objdump calls, got {len(calls)}: {calls}"
        assert cnt_m == expected_insns, f"multi fallback insn_count mismatch: got {cnt_m}, want {expected_insns}"
        return errs_m

    clean_m = run_multi_fallback(False)
    assert clean_m == [], f"expected 0 errors on clean multi-fallback, got: {clean_m}"
    bad_m = run_multi_fallback(True)
    for idx in (0, 5, 11):
        assert any(f"fb_{idx}:" in e and "0f 38" in e for e in bad_m), f"missed fb_{idx} violation: {bad_m}"
    assert len(bad_m) == 3, f"expected exactly 3 errors on mutant multi-fallback, got: {bad_m}"

    # Regression test: _build_fallback_elf packs scattered fallback slices from a
    # real ELF64 into one tiny synthetic ELF64 (omitting gaps) and disassembles
    # them in a single objdump call while catching violations in every slice.
    def make_multi_sym_elf(path, inject_bad):
        clean_fb = b"\x66\x0f\xc5\xc0\x01\xc3"  # pextrw $1,%xmm0,%eax; ret
        bad_fb = b"\x66\x0f\x38\xcf\xc1\xc3"    # gf2p8mulb %xmm1,%xmm0; ret
        gap_bad = b"\x66\x0f\x38\xcf\xc1\xc3"   # excluded from fb ranges
        text = bytearray()
        base_va = 0x401000
        ranges_e = []
        syms_e = {}
        ends_e = {}
        for i in range(6):
            fb_off = len(text)
            fb_va = base_va + fb_off
            use_bad = inject_bad and i in (0, 2, 5)
            text.extend(bad_fb if use_bad else clean_fb)
            text.extend(b"\x90" * 10)  # pad to 16 bytes
            gap_va = base_va + len(text)
            text.extend(gap_bad)
            text.extend(b"\x90" * 10)
            ranges_e.append((fb_va, gap_va))
            syms_e[fb_va] = (f"sfb_{i}", gap_va)
            ends_e[(None, f"sfb_{i}", fb_va)] = gap_va
            ends_e[(None, f"sgap_{i}", gap_va)] = gap_va + 16
        shstr = b"\0.text\0.symtab\0.strtab\0.shstrtab\0"
        strtab = bytearray(b"\0")
        sym_recs = [struct.pack("<IBBHQQ", 0, 0, 0, 0, 0, 0)]
        for i in range(6):
            fb_va, gap_va = ranges_e[i]
            for nm, addr in ((f"sfb_{i}", fb_va), (f"sgap_{i}", gap_va)):
                no = len(strtab)
                strtab.extend(nm.encode("ascii") + b"\0")
                sym_recs.append(struct.pack("<IBBHQQ", no, (1 << 4) | 2, 0, 1, addr, 16))
        sym_bytes = b"".join(sym_recs)
        blob = bytearray(64)
        text_off = len(blob)
        blob.extend(text)
        while len(blob) % 8:
            blob.append(0)
        sym_off = len(blob)
        blob.extend(sym_bytes)
        str_off = len(blob)
        blob.extend(strtab)
        shstr_off = len(blob)
        blob.extend(shstr)
        while len(blob) % 8:
            blob.append(0)
        sh_off = len(blob)
        shs = [
            struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
            struct.pack("<IIQQQQIIQQ", 1, 1, 6, base_va, text_off, len(text), 0, 0, 16, 0),
            struct.pack("<IIQQQQIIQQ", 7, 2, 0, 0, sym_off, len(sym_bytes), 3, 1, 8, 24),
            struct.pack("<IIQQQQIIQQ", 15, 3, 0, 0, str_off, len(strtab), 0, 0, 1, 0),
            struct.pack("<IIQQQQIIQQ", 23, 3, 0, 0, shstr_off, len(shstr), 0, 0, 1, 0),
        ]
        blob.extend(b"".join(shs))
        eh = bytearray(64)
        eh[0:4] = b"\x7fELF"
        eh[4], eh[5], eh[6] = 2, 1, 1
        struct.pack_into("<HHI", eh, 16, 2, 62, 1)
        struct.pack_into("<Q", eh, 40, sh_off)
        struct.pack_into("<HHHHHH", eh, 52, 64, 0, 0, 64, len(shs), 4)
        blob[0:64] = eh
        with open(path, "wb") as f:
            f.write(blob)
        return ranges_e, syms_e, ends_e

    real_objdump = None
    for d in os.environ.get("PATH", "").split(os.pathsep):
        cand = os.path.join(d, "objdump")
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            real_objdump = cand
            break
    with tempfile.TemporaryDirectory() as td:
        for inject_bad in (False, True):
            ep = os.path.join(td, f"src_{int(inject_bad)}.elf")
            sp = os.path.join(td, f"fb_{int(inject_bad)}.elf")
            ranges_e, syms_e, ends_e = make_multi_sym_elf(ep, inject_bad)
            assert _build_fallback_elf(ep, ranges_e, syms_e, sp) is True
            slices = _read_elf64_exec_section_slices(sp)
            assert slices is not None and len(slices) == 6, slices
            assert [s[1] for s in slices] == [r[0] for r in ranges_e]
            assert all(len(s[3]) == 16 for s in slices)
            # Clean synthetic ELF must not carry forbidden bytes from gap slices.
            if not inject_bad:
                assert all(b"\x66\x0f\x38\xcf\xc1" not in s[3] for s in slices)
            if real_objdump is not None:
                log_p = os.path.join(td, f"calls_{int(inject_bad)}.log")
                wrap_dir = os.path.join(td, f"wrap_{int(inject_bad)}")
                os.mkdir(wrap_dir)
                wp = os.path.join(wrap_dir, "objdump")
                with open(wp, "w", encoding="utf-8") as f:
                    f.write(f"#!/bin/sh\necho \"$*\" >> {log_p!r}\nexec {real_objdump!r} \"$@\"\n")
                os.chmod(wp, 0o755)
                old_p = os.environ["PATH"]
                os.environ["PATH"] = wrap_dir + os.pathsep + old_p
                try:
                    fb_e, fb_c = _run_coalesced_fallbacks(
                        ep, ranges_e, ends=ends_e, allowlist_key=None,
                        jtbl_ranges=None, jtbl_fn_ends=None,
                        redisassemble_fn=None, sym_labels=syms_e,
                    )
                finally:
                    os.environ["PATH"] = old_p
                calls = open(log_p, "r", encoding="utf-8").read().splitlines()
                assert len(calls) == 1, f"expected 1 synthetic ELF objdump call, got {len(calls)}: {calls}"
                assert fb_c == 6 * 12, f"unexpected synthetic ELF insn_count: {fb_c}"  # pextrw/gf2p8mulb + ret + 10 nop
                if not inject_bad:
                    assert fb_e == [], f"expected 0 errors on clean synthetic ELF, got: {fb_e}"
                else:
                    assert len(fb_e) == 3, f"expected 3 errors on mutant synthetic ELF, got: {fb_e}"
                    for idx in (0, 2, 5):
                        assert any(f"sfb_{idx}:" in e and "0f 38" in e for e in fb_e), f"missed sfb_{idx}: {fb_e}"
                    assert not any("sgap_" in e for e in fb_e), f"unexpected gap error: {fb_e}"

    print("check-x86-64-baseline.py --self-test: PASS")


def main(argv):
    if argv == ["--self-test"]:
        self_test()
        return 0
    if not argv or argv[0] in ("-h", "--help"):
        sys.stderr.write(
            "usage: check-x86-64-baseline.py [--self-test | [--unstripped-pair STRIPPED=UNSTRIPPED | --notes-only FILE | FILE] ...]\n"
        )
        return 2
    items = []
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--unstripped-pair":
            if i + 1 >= len(argv):
                sys.stderr.write("FAIL: --unstripped-pair requires STRIPPED=UNSTRIPPED\n")
                return 2
            stripped, sep, unstripped = argv[i + 1].partition("=")
            if not sep or not stripped or not unstripped:
                sys.stderr.write(f"FAIL: invalid --unstripped-pair {argv[i + 1]!r} (expected STRIPPED=UNSTRIPPED)\n")
                return 2
            items.append(("pair", stripped, unstripped))
            i += 2
        elif arg == "--notes-only":
            if i + 1 >= len(argv):
                sys.stderr.write("FAIL: --notes-only requires FILE\n")
                return 2
            items.append(("notes", argv[i + 1], None))
            i += 2
        elif arg.startswith("-"):
            sys.stderr.write(f"FAIL: unknown option {arg}\n")
            return 2
        else:
            items.append(("path", arg, None))
            i += 1
    def check_item(item):
        kind, a, b = item
        if kind == "pair":
            return check_unstripped_pair(a, b)
        if kind == "notes":
            return check_notes_only(a)
        return check_path(a)

    all_errors = []
    total_insns = 0
    try:
        if len(items) == 1:
            results = [check_item(items[0])]
        else:
            # Overlap small artifacts (qbe, archives, std-c-obj) with bin/pionc.
            n_workers = min(4, len(items))
            results = [None] * len(items)
            fatal = []
            lock = threading.Lock()
            next_idx = [0]

            def worker():
                while True:
                    with lock:
                        if fatal or next_idx[0] >= len(items):
                            return
                        idx = next_idx[0]
                        next_idx[0] += 1
                    try:
                        results[idx] = check_item(items[idx])
                    except (OSError, RuntimeError) as exc:
                        with lock:
                            fatal.append((idx, exc))
                        return

            threads = [threading.Thread(target=worker) for _ in range(n_workers)]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
            if fatal:
                raise min(fatal, key=lambda x: x[0])[1]
        for errs, cnt in results:
            total_insns += cnt
            all_errors.extend(errs)
    except (OSError, RuntimeError) as exc:
        sys.stderr.write(f"FAIL: {exc}\n")
        return 1
    if all_errors:
        for err in all_errors:
            sys.stderr.write(f"FAIL: {err}\n")
        return 1
    print(f"Verified {len(items)} Linux x86_64 ELF artifact(s) ({total_insns} instructions): baseline x86-64 OK")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
