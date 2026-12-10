"""Writes small synthetic executables for `pionc diag deps` / `diag native-size`:
ELF64 dynamic (PT_INTERP, DT_NEEDED, .gnu.version_r) and static, PE32+ x64 and
ARM64 (import + delay-import tables, COFF symbol table), Mach-O 64 (dylibs)."""
import struct
import sys

out = sys.argv[1]


def put(buf, off, data):
    buf[off:off + len(data)] = data


def elf(machine, dynamic):
    b = bytearray(0x400)
    base = 0x400000
    phnum = 3 if dynamic else 1
    put(b, 0, b"\x7fELF" + bytes([2, 1, 1]) + bytes(9))
    put(b, 16, struct.pack("<HHIQQQIHHHHHH", 2, machine, 1, base, 64, 0, 0, 64, 56, phnum, 64, 0, 0))
    interp = b"/lib64/ld-linux-x86-64.so.2\0"
    interp_off = 0x200
    put(b, interp_off, interp)
    strtab_off = 0x240
    names = [b"", b"libc.so.6", b"libm.so.6", b"GLIBC_2.17", b"GLIBC_2.28", b"GLIBC_PRIVATE", b"GLIBC_2.3.4"]
    stroff = {}
    s = bytearray()
    for n in names:
        stroff[n] = len(s)
        s += n + b"\0"
    put(b, strtab_off, bytes(s))
    vn_off = 0x2c0
    vers = [b"GLIBC_2.17", b"GLIBC_2.28", b"GLIBC_PRIVATE", b"GLIBC_2.3.4"]
    put(b, vn_off, struct.pack("<HHIII", 1, len(vers), stroff[b"libc.so.6"], 16, 0))
    for i, v in enumerate(vers):
        nxt = 16 if i + 1 < len(vers) else 0
        put(b, vn_off + 16 + 16 * i, struct.pack("<IHHII", 0, 0, i + 2, stroff[v], nxt))
    dyn_off = 0x340
    dyn = [(1, stroff[b"libc.so.6"]), (1, stroff[b"libm.so.6"]), (5, base + strtab_off), (10, len(s)),
           (0x6ffffffe, base + vn_off), (0x6fffffff, 1), (0, 0)]
    for i, (t, v) in enumerate(dyn):
        put(b, dyn_off + 16 * i, struct.pack("<QQ", t, v))
    ph = [(1, 5, 0, base, base, len(b), len(b), 0x1000)]
    if dynamic:
        ph.append((3, 4, interp_off, base + interp_off, base + interp_off, len(interp), len(interp), 1))
        ph.append((2, 6, dyn_off, base + dyn_off, base + dyn_off, 16 * len(dyn), 16 * len(dyn), 8))
    for i, p in enumerate(ph):
        put(b, 64 + 56 * i, struct.pack("<IIQQQQQQ", *p))
    if not dynamic:
        b[interp_off:] = bytes(len(b) - interp_off)
    return bytes(b)


def pe(machine):
    b = bytearray(0xA00)
    put(b, 0, b"MZ")
    put(b, 0x3C, struct.pack("<I", 0x80))
    put(b, 0x80, b"PE\0\0")
    symoff, nsyms = 0x800, 5
    put(b, 0x84, struct.pack("<HHIIIHH", machine, 2, 0, symoff, nsyms, 240, 0x22))
    opt = 0x98
    put(b, opt, struct.pack("<H", 0x20B))
    put(b, opt + 24, struct.pack("<Q", 0x140000000))
    put(b, opt + 48, struct.pack("<HH", 6, 0))  # subsystem version: Windows Vista+
    put(b, opt + 68, struct.pack("<H", 3))  # IMAGE_SUBSYSTEM_WINDOWS_CUI
    put(b, opt + 108, struct.pack("<I", 16))
    put(b, opt + 112 + 8 * 1, struct.pack("<II", 0x2000, 60))
    put(b, opt + 112 + 8 * 13, struct.pack("<II", 0x2100, 64))
    sec = opt + 240
    put(b, sec, b".text\0\0\0" + struct.pack("<IIIIIIHHI", 0x100, 0x1000, 0x200, 0x400, 0, 0, 0, 0, 0x60000020))
    put(b, sec + 40, b".idata\0\0" + struct.pack("<IIIIIIHHI", 0x200, 0x2000, 0x200, 0x600, 0, 0, 0, 0, 0xC0000040))
    idata = 0x600
    def rva2off(r):
        return idata + (r - 0x2000)
    names = {0x2080: b"KERNEL32.dll\0", 0x2090: b"WS2_32.dll\0", 0x20A0: b"KERNEL32.dll\0", 0x2180: b"USER32.dll\0"}
    for r, n in names.items():
        put(b, rva2off(r), n)
    # Import lookup / address tables: one empty (null-terminated) thunk list
    # at 0x20C0, so reference tools (objdump -p) read the directory too.
    put(b, rva2off(0x2000), struct.pack("<IIIII", 0x20C0, 0, 0, 0x2080, 0x20C0))
    put(b, rva2off(0x2014), struct.pack("<IIIII", 0x20C0, 0, 0, 0x2090, 0x20C0))
    put(b, rva2off(0x2100), struct.pack("<IIIIIIII", 1, 0x2180, 0, 0, 0, 0, 0, 0))
    long_name = b"helper_function_long_name"
    strtab = struct.pack("<I", 4 + len(long_name) + 1) + long_name + b"\0"
    put(b, symoff, b"main\0\0\0\0" + struct.pack("<IhHBB", 0x0, 1, 0x20, 2, 0))
    put(b, symoff + 18, struct.pack("<II", 0, 4) + struct.pack("<IhHBB", 0x40, 1, 0x20, 3, 0))
    put(b, symoff + 36, b"gdata\0\0\0" + struct.pack("<IhHBB", 0x10, 2, 0, 2, 0))
    # A function symbol with one function-definition auxiliary record.
    put(b, symoff + 54, b"aux_fn\0\0" + struct.pack("<IhHBB", 0x80, 1, 0x20, 2, 1))
    put(b, symoff + 72, bytes(18))
    put(b, symoff + 90, strtab)
    return bytes(b)


def macho_minos(minos):
    # MH_EXECUTE | MH_PIE with LC_BUILD_VERSION (platform macos, minos X.Y).
    major, minor = minos
    c = struct.pack("<IIIIII", 0x32, 24, 1, (major << 16) | (minor << 8), 0, 0)
    return struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 1, len(c), 0x200000, 0) + c


def elf_shared_no_deps():
    # ET_DYN without PT_INTERP / DT_NEEDED: a shared object, not a static executable.
    b = bytearray(elf(62, False))
    put(b, 16, struct.pack("<H", 3))
    return bytes(b)


def macho():
    cmds = bytearray()
    for cmd, name in ((0xC, b"/usr/lib/libSystem.B.dylib\0"), (0x80000018, b"/usr/lib/libfoo.1.dylib\0")):
        size = (24 + len(name) + 7) // 8 * 8
        c = bytearray(size)
        put(c, 0, struct.pack("<IIIIII", cmd, size, 24, 2, 0x10000, 0x10000))
        put(c, 24, name)
        cmds += c
    hdr = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 2, len(cmds), 0, 0)
    return hdr + bytes(cmds)


def macho_vers(cmds):
    # MH_EXECUTE | MH_PIE, arm64, with the given version load commands:
    # ("build", platform, (major, minor)) or ("min", cmd, (major, minor)).
    c = b""
    for kind, what, (major, minor) in cmds:
        v = (major << 16) | (minor << 8)
        if kind == "build":
            c += struct.pack("<IIIIII", 0x32, 24, what, v, 0, 0)
        else:
            c += struct.pack("<IIII", what, 16, v, 0)
    return struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, len(cmds), len(c), 0x200000, 0) + c


def elf_no_verneed():
    # Dynamic ELF needing libc.so.6 without .gnu.version_r (DT_VERNEED gone).
    b = bytearray(elf(62, True))
    put(b, 0x340 + 16 * 4, struct.pack("<QQ", 0, 0))
    return bytes(b)


def elf_filter():
    # libm.so.6 named by DT_FILTER instead of DT_NEEDED: still a dependency.
    b = bytearray(elf(62, True))
    put(b, 0x340 + 16 * 1, struct.pack("<Q", 0x7FFFFFFF))
    return bytes(b)


def pe_no_imports():
    # No import / delay-import directory (and no .idata section): no DLLs.
    b = bytearray(pe(0x8664))
    opt = 0x98
    put(b, opt + 112 + 8 * 1, bytes(8))
    put(b, opt + 112 + 8 * 13, bytes(8))
    put(b, opt + 240 + 40, b".rdata\0\0")
    return bytes(b)


for name, data in (
    ("macho_noversion", macho_vers([])),
    ("macho_zippered", macho_vers([("build", 1, (11, 0)), ("build", 6, (14, 0))])),
    ("macho_catalyst", macho_vers([("build", 6, (14, 0))])),
    ("macho_ios", macho_vers([("build", 2, (14, 0))])),
    ("macho_vmin_macos", macho_vers([("min", 0x24, (10, 13))])),
    ("bad_macho_two_macos", macho_vers([("build", 1, (11, 0)), ("build", 1, (12, 0))])),
    ("bad_macho_build_and_min", macho_vers([("build", 1, (11, 0)), ("min", 0x24, (10, 13))])),
    ("elf_noverneed", elf_no_verneed()),
    ("elf_filter", elf_filter()),
    ("pe_noimports.exe", pe_no_imports()),
):
    with open(f"{out}/{name}", "wb") as f:
        f.write(data)


for name, data in (
    ("elf_dyn", elf(62, True)),
    ("elf_static", elf(183, False)),
    ("pe_x64.exe", pe(0x8664)),
    ("pe_arm64.exe", pe(0xAA64)),
    ("macho", macho()),
    ("truncated", b"\x7fELF\x02\x01"),
    ("macho_minos11", macho_minos((11, 0))),
    ("elf_shared", elf_shared_no_deps()),
    ("pe_nosym.exe", bytes(pe(0x8664)[:0x84 + 8]) + struct.pack("<II", 0, 0) + bytes(pe(0x8664)[0x84 + 16:])),
):
    with open(f"{out}/{name}", "wb") as f:
        f.write(data)


# Malformed inputs from review findings: each must give a result or
# E_DIAG_DEPS_FORMAT, never a panic, and never pass a gate it cannot check.
def macho_short_dylib():
    # LC_LOAD_DYLIB with cmdsize 8 as the last bytes of the file.
    return struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 1, 8, 0, 0) + struct.pack("<II", 0xC, 8)


def macho_cmds_past_sizeofcmds():
    # sizeofcmds covers one 8-byte command, ncmds says 2: the second must not be read.
    c1 = struct.pack("<II", 0x1B, 8)
    name = b"/usr/lib/evil.dylib\0"
    c2 = bytearray((24 + len(name) + 7) // 8 * 8)
    put(c2, 0, struct.pack("<IIIIII", 0xC, len(c2), 24, 0, 0, 0))
    put(c2, 24, name)
    return struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 2, 8, 0, 0) + c1 + bytes(c2)


def pe_short_opt(opt_size, magic):
    b = bytearray(0x80 + 24 + 2)
    put(b, 0, b"MZ")
    put(b, 0x3C, struct.pack("<I", 0x80))
    put(b, 0x80, b"PE\0\0")
    put(b, 0x84, struct.pack("<HHIIIHH", 0x8664, 0, 0, 0, 0, opt_size, 0x22))
    if magic is not None:
        put(b, 0x98, struct.pack("<H", magic))
    return bytes(b)


def elf_verneednum_negative():
    b = bytearray(elf(62, True))
    # dyn[5] is (DT_VERNEEDNUM, 1): make its value 0x8000000000000001.
    put(b, 0x340 + 16 * 5 + 8, struct.pack("<Q", 0x8000000000000001))
    # and the second version name GLIBC_2.28 -> GLIBC_2.99 (same length).
    i = b.index(b"GLIBC_2.28")
    put(b, i, b"GLIBC_2.99")
    return bytes(b)


def elf_interp_unterminated():
    b = bytearray(elf(62, True))
    # PT_INTERP (phdr 1) p_filesz = 5: only "/lib6" belongs to it.
    put(b, 64 + 56 + 32, struct.pack("<Q", 5))
    return bytes(b)


def pe_dirs_past_opt():
    # NumberOfRvaAndSizes = 16, but SizeOfOptionalHeader ends after directory
    # 0: the import directory (1) cannot be read, so no gate may pass.
    b = bytearray(pe(0x8664))
    put(b, 0x84 + 16, struct.pack("<H", 112 + 8))
    return bytes(b)


# Second review (each passed a gate before): every one is E_DIAG_DEPS_FORMAT.
DYN = 0x340  # dyn[0..6]: NEEDED, NEEDED, STRTAB, STRSZ, VERNEED, VERNEEDNUM, NULL


def elf99():
    b = bytearray(elf(62, True))
    i = b.index(b"GLIBC_2.28")
    put(b, i, b"GLIBC_2.99")
    return b


def elf_verneednum_zero():
    b = elf99()
    put(b, DYN + 16 * 5 + 8, struct.pack("<Q", 0))
    return bytes(b)


def elf_verneednum_missing():
    b = elf99()
    put(b, DYN + 16 * 5, struct.pack("<QQ", 0, 0))
    return bytes(b)


def elf_vn_next_past_count():
    # Two Verneed records, DT_VERNEEDNUM still 1: the second (GLIBC_2.99) must not be dropped.
    b = elf99()
    put(b, 0x2C0 + 2, struct.pack("<H", 1))  # first record: GLIBC_2.17 only
    put(b, 0x2C0 + 16 + 12, struct.pack("<I", 0))
    put(b, 0x2C0 + 12, struct.pack("<I", 0x40))  # first record: vn_next -> 0x300
    put(b, 0x300, struct.pack("<HHIII", 1, 1, 0, 16, 0))
    put(b, 0x310, struct.pack("<IHHII", 0, 0, 9, b.index(b"GLIBC_2.99") - 0x240, 0))
    return bytes(b)


def elf_vna_next_past_count():
    # vn_cnt 1, but the first Vernaux links on to the others.
    b = elf99()
    put(b, 0x2C0 + 2, struct.pack("<H", 1))
    return bytes(b)


def elf_two_interp_two_dynamic():
    # Two more program headers: an empty PT_INTERP and a PT_DYNAMIC holding DT_NULL only.
    b = elf99()
    put(b, 56, struct.pack("<H", 5))
    put(b, 0x3C0, b"\0" + bytes(15))
    put(b, 64 + 56 * 3, struct.pack("<IIQQQQQQ", 3, 4, 0x3C0, 0x4003C0, 0x4003C0, 1, 1, 1))
    put(b, 64 + 56 * 4, struct.pack("<IIQQQQQQ", 2, 6, 0x3D0, 0x4003D0, 0x4003D0, 16, 16, 8))
    return bytes(b)


def elf_empty_interp():
    b = elf99()
    put(b, 0x200, b"\0")
    return bytes(b)


def elf_strsz_top_bit():
    b = elf99()
    put(b, DYN + 16 * 3 + 8, struct.pack("<Q", 0x8000000000000010))
    return bytes(b)


def elf_dup_strtab():
    # DT_STRTAB twice (the second pointing elsewhere).
    b = elf99()
    put(b, DYN + 16 * 1, struct.pack("<QQ", 5, 0x400000))
    return bytes(b)


def elf_needed_with_path():
    # DT_NEEDED "/tmp/evil/libc.so.6": a valid file whose gate must fail.
    b = bytearray(elf(62, True))
    i = b.index(b"libc.so.6\0")
    j = 0x3B0
    put(b, j, b"/tmp/evil/libc.so.6\0")
    put(b, DYN + 8, struct.pack("<Q", j - 0x240))
    put(b, DYN + 16 * 3 + 8, struct.pack("<Q", 0x3D0 - 0x240))
    return bytes(b)


def pe_section_past_eof():
    b = bytearray(pe(0x8664))
    put(b, 0x98 + 240 + 16, struct.pack("<II", 0x100000, 0x100000))
    return bytes(b)


def pe_strtab_past_eof():
    b = bytearray(pe(0x8664))
    put(b, 0x800 + 90, struct.pack("<I", 0x100000))
    return bytes(b)


def pe_empty_dll_name():
    b = bytearray(pe(0x8664))
    put(b, 0x600 + 0x90, b"\0")  # WS2_32.dll -> ""
    return bytes(b)


def pe_imagebase_overflow():
    b = bytearray(pe(0x8664))
    put(b, 0x98 + 24, struct.pack("<Q", 0x7FFFFFFFFFFFEFF0))
    return bytes(b)


for name, data in (
    ("bad_elf_verneednum0", elf_verneednum_zero()),
    ("bad_elf_verneednum_missing", elf_verneednum_missing()),
    ("bad_elf_vn_next", elf_vn_next_past_count()),
    ("bad_elf_vna_next", elf_vna_next_past_count()),
    ("bad_elf_two_interp", elf_two_interp_two_dynamic()),
    ("bad_elf_empty_interp", elf_empty_interp()),
    ("bad_elf_strsz", elf_strsz_top_bit()),
    ("bad_elf_dup_strtab", elf_dup_strtab()),
    ("elf_needed_path", elf_needed_with_path()),
    ("bad_pe_sec_eof.exe", pe_section_past_eof()),
    ("bad_pe_strtab.exe", pe_strtab_past_eof()),
    ("bad_pe_imagebase.exe", pe_imagebase_overflow()),
    ("bad_pe_empty_dll.exe", pe_empty_dll_name()),
    ("not_a_binary.txt", b"hello world\n"),
):
    with open(f"{out}/{name}", "wb") as f:
        f.write(data)

for name, data in (
    ("bad_macho_short_dylib", macho_short_dylib()),
    ("bad_macho_sizeofcmds", macho_cmds_past_sizeofcmds()),
    ("bad_pe_opt0.exe", pe_short_opt(0, None)),
    ("bad_pe_opt2.exe", pe_short_opt(2, 0x20B)),
    ("bad_elf_verneednum", elf_verneednum_negative()),
    ("bad_elf_interp", elf_interp_unterminated()),
    ("bad_pe_dirs_past_opt.exe", pe_dirs_past_opt()),
):
    with open(f"{out}/{name}", "wb") as f:
        f.write(data)
