#include "all.h"

/*
 * Direct 64-bit x86_64 object (.o / .obj) emitter:
 *  - ELF64 for amd64_sysv (Linux / Android x86_64)
 *  - PE/COFF (standard & BIGOBJ) + x64 SEH (.pdata/.xdata) for amd64_win
 * Self-contained definitions (compiles cleanly on Linux, macOS, and Windows).
 */

/* ---- PE/COFF constants (amd64_win) ---- */

#define IMAGE_FILE_MACHINE_AMD64         0x8664u
#define COFF_MAX_STD_SECTIONS            65279u

#define IMAGE_SCN_CNT_CODE               0x00000020u
#define IMAGE_SCN_CNT_INITIALIZED_DATA   0x00000040u
#define IMAGE_SCN_CNT_UNINITIALIZED_DATA 0x00000080u
#define IMAGE_SCN_LNK_REMOVE             0x00000800u
#define IMAGE_SCN_LNK_COMDAT             0x00001000u
#define IMAGE_SCN_LNK_NRELOC_OVFL        0x01000000u
#define IMAGE_SCN_MEM_EXECUTE            0x20000000u
#define IMAGE_SCN_MEM_READ               0x40000000u
#define IMAGE_SCN_MEM_WRITE              0x80000000u

#define IMAGE_SYM_CLASS_EXTERNAL         2u
#define IMAGE_SYM_CLASS_STATIC           3u
#define IMAGE_SYM_DTYPE_FUNCTION         0x20u

#define IMAGE_COMDAT_SELECT_NODUPLICATES 1u
#define IMAGE_COMDAT_SELECT_ANY          2u
#define IMAGE_COMDAT_SELECT_ASSOCIATIVE  5u

#define IMAGE_REL_AMD64_ADDR64           1u
#define IMAGE_REL_AMD64_ADDR32           2u
#define IMAGE_REL_AMD64_ADDR32NB         3u
#define IMAGE_REL_AMD64_REL32            4u

/* Windows x64 SEH UNWIND_CODE operations */
#define UWOP_PUSH_NONVOL                 0u
#define UWOP_ALLOC_LARGE                 1u
#define UWOP_ALLOC_SMALL                 2u
#define UWOP_SET_FPREG                   3u
#define UWOP_SAVE_XMM128                 8u
#define UWOP_SAVE_XMM128_FAR             9u

/* ---- ELF64 constants & wire structures ---- */

#define EI_NIDENT 16

#define ELFCLASS64   2
#define ELFDATA2LSB  1
#define EV_CURRENT   1
#define ELFOSABI_NONE 0

#define ET_REL     1
#define EM_X86_64 62

#define SHT_NULL     0u
#define SHT_PROGBITS 1u
#define SHT_SYMTAB   2u
#define SHT_STRTAB   3u
#define SHT_RELA     4u
#define SHT_NOBITS   8u
#define SHT_SYMTAB_SHNDX 18u
#define SHT_LLVM_ADDRSIG 0x6fff4c03u

#define SHF_WRITE     0x1ULL
#define SHF_ALLOC     0x2ULL
#define SHF_EXECINSTR 0x4ULL
#define SHF_INFO_LINK 0x40ULL
#define SHF_TLS       0x400ULL
#define SHF_EXCLUDE   0x80000000ULL

#define SHN_UNDEF     0u
#define SHN_LORESERVE 0xff00u
#define SHN_ABS       0xfff1u
#define SHN_COMMON    0xfff2u
#define SHN_XINDEX    0xffffu

#define STB_LOCAL  0u
#define STB_GLOBAL 1u
#define STB_WEAK   2u

#define STT_NOTYPE  0u
#define STT_OBJECT  1u
#define STT_FUNC    2u
#define STT_SECTION 3u
#define STT_FILE    4u
#define STT_TLS     6u

#define ELF64_ST_INFO(b, t) ((uint8_t)(((b) << 4) | ((t) & 0xfu)))
#define ELF64_R_INFO(s, t)  ((((uint64_t)(s)) << 32) | ((uint64_t)(t) & 0xffffffffULL))

#define R_X86_64_64       1u
#define R_X86_64_PC32     2u
#define R_X86_64_PLT32    4u
#define R_X86_64_GOTPCREL 9u
#define R_X86_64_32       10u
#define R_X86_64_32S      11u
#define R_X86_64_GOTTPOFF 22u
#define R_X86_64_TPOFF32  23u

typedef struct {
	uint8_t  e_ident[EI_NIDENT];
	uint16_t e_type;
	uint16_t e_machine;
	uint32_t e_version;
	uint64_t e_entry;
	uint64_t e_phoff;
	uint64_t e_shoff;
	uint32_t e_flags;
	uint16_t e_ehsize;
	uint16_t e_phentsize;
	uint16_t e_phnum;
	uint16_t e_shentsize;
	uint16_t e_shnum;
	uint16_t e_shstrndx;
} Elf64_Ehdr;

typedef struct {
	uint32_t sh_name;
	uint32_t sh_type;
	uint64_t sh_flags;
	uint64_t sh_addr;
	uint64_t sh_offset;
	uint64_t sh_size;
	uint32_t sh_link;
	uint32_t sh_info;
	uint64_t sh_addralign;
	uint64_t sh_entsize;
} Elf64_Shdr;

typedef struct {
	uint32_t st_name;
	uint8_t  st_info;
	uint8_t  st_other;
	uint16_t st_shndx;
	uint64_t st_value;
	uint64_t st_size;
} Elf64_Sym;

typedef struct {
	uint64_t r_offset;
	uint64_t r_info;
	int64_t  r_addend;
} Elf64_Rela;

MAKESURE(elf64_ehdr_size, sizeof(Elf64_Ehdr) == 64);
MAKESURE(elf64_shdr_size, sizeof(Elf64_Shdr) == 64);
MAKESURE(elf64_sym_size,  sizeof(Elf64_Sym)  == 24);
MAKESURE(elf64_rela_size, sizeof(Elf64_Rela) == 24);

/* ---- Dynamic buffers, sections, symbols ---- */

#define SYM_NONE 0xffffffffu

typedef struct {
	uint8_t *data;
	size_t len;
	size_t cap;
} Buf;

typedef struct {
	uint64_t offset;
	uint32_t sym_idx;
	uint32_t type;
	int64_t  addend;
	int      is_sec_rel;     /* COFF: sym_idx refers to E0.secs[] section symbol */
	int      is_direct_call; /* COFF: direct call reloc (REL32), excluded from .llvm_addrsig */
} Reloc;

typedef struct {
	char *name;
	uint32_t type;
	uint64_t flags;
	uint64_t align;
	int is_nobits;
	int has_sym;
	int private_literal;
	Buf buf;
	uint64_t nb_size;
	Reloc *relocs;
	size_t nrelocs;
	size_t cap_relocs;
	/* Layout fields filled in finish() */
	uint32_t out_shndx;
	uint32_t sh_name_off;
	uint32_t rela_sh_name_off;
	uint64_t fileoff;
	uint64_t rela_fileoff;
	/* COFF metadata */
	uint32_t coff_flags;
	uint8_t  coff_comdat_sel;
	int      coff_comdat_sym;
	int      coff_assoc_sec;
	uint32_t coff_sec_sym_out;
} Sec;

typedef struct {
	char *name;
	uint32_t hash;
	int defined;
	int is_export;
	int is_weak;
	int is_common;
	uint8_t st_type;
	int sec_idx;
	uint64_t offset;       /* offset in section, or alignment if common */
	uint64_t size;         /* st_size */
	int keep_name;         /* referenced by a non-linear relocation */
	int is_priv;           /* compiler-private TU-local symbol (excluded from sym_ht) */
} SymEnt;

static int
sym_is_global(const SymEnt *e)
{
	return e->is_export || e->is_weak;
}

typedef struct {
	uint32_t disp_off;     /* offset of 4-byte rel32 in .text */
	uint32_t next_pc;      /* offset of instruction after branch */
	uint32_t target_bid;
	uint8_t is_cond;       /* 1 = jcc (0f 8x -> 7x), 0 = jmp (e9 -> eb) */
	uint8_t cc;            /* condition code for jcc */
	uint8_t guard_len;     /* bytes through near jcc, including fused op; 0 if unguarded */
	uint8_t pad;
} BrFixup;

typedef struct {
	uint32_t entry_off;
	uint32_t tbl_base_off;
	uint32_t target_bid;
} JtblFixup;

enum {
	SEC_TEXT = 0,
	SEC_RODATA,
	SEC_DATA,
	SEC_BSS,
	SEC_TDATA,
	SEC_TBSS,
	SEC_BUILTIN_COUNT
};

typedef struct {
	Sec *secs;
	size_t nsecs;
	size_t cap_secs;
	int cur_text_sec;

	SymEnt *syms;
	size_t nsyms;
	size_t cap_syms;

	uint32_t *sym_ht;
	size_t sym_ht_cap;
	/* 1-based SymEnt indices for compiler-private TU-local FP rounding helpers
	 * (never inserted into sym_ht, so user FFI symbols with any name stay distinct). */
	uint32_t priv_syms[6];

	/* Current data definition state */
	char *dat_name;
	Lnk dat_lnk;
	char *dat_sec_str;
	char *dat_secf_str;
	int dat_sec_idx;
	int64_t dat_zero;
	uint32_t dat_sym_idx;
	uint64_t dat_start_off;

	/* COFF output state (amd64_win) */
	int is_coff;
	int coff_rdata_sec;
	int coff_data_sec;
	int coff_bss_sec;
	int coff_pdata_sec;
	int coff_xdata_sec;
} ElfObj;

static ElfObj E0;

static void
buf_reserve_slow(Buf *b, size_t extra)
{
	if (extra > SIZE_MAX - b->len)
		die("elf: buffer size overflow");
	size_t need = b->len + extra;
	size_t ncap = b->cap ? b->cap * 2 : 256;
	while (ncap < need) {
		if (ncap > SIZE_MAX / 2) {
			ncap = need;
			break;
		}
		ncap *= 2;
	}
	b->data = realloc(b->data, ncap);
	if (!b->data)
		die("elf: out of memory");
	b->cap = ncap;
}

static inline void
buf_reserve(Buf *b, size_t extra)
{
	if (extra > b->cap - b->len)
		buf_reserve_slow(b, extra);
}

static void
buf_put(Buf *b, const void *src, size_t n)
{
	if (n == 0)
		return;
	buf_reserve(b, n);
	memcpy(b->data + b->len, src, n);
	b->len += n;
}

static void
buf_put_zeros(Buf *b, size_t n)
{
	if (n == 0)
		return;
	buf_reserve(b, n);
	memset(b->data + b->len, 0, n);
	b->len += n;
}

static inline void
buf_put_u8(Buf *b, uint8_t v)
{
	buf_reserve(b, 1);
	b->data[b->len++] = v;
}

static inline void
buf_put_u16(Buf *b, uint16_t v)
{
	uint8_t t[2];
	t[0] = (uint8_t)(v & 0xffu);
	t[1] = (uint8_t)((v >> 8) & 0xffu);
	buf_put(b, t, 2);
}

static inline void
buf_put_u32(Buf *b, uint32_t v)
{
	uint8_t t[4];
	t[0] = (uint8_t)(v & 0xffu);
	t[1] = (uint8_t)((v >> 8) & 0xffu);
	t[2] = (uint8_t)((v >> 16) & 0xffu);
	t[3] = (uint8_t)((v >> 24) & 0xffu);
	buf_put(b, t, 4);
}

static inline void
buf_put_u64(Buf *b, uint64_t v)
{
	uint8_t t[8];
	t[0] = (uint8_t)(v & 0xffu);
	t[1] = (uint8_t)((v >> 8) & 0xffu);
	t[2] = (uint8_t)((v >> 16) & 0xffu);
	t[3] = (uint8_t)((v >> 24) & 0xffu);
	t[4] = (uint8_t)((v >> 32) & 0xffu);
	t[5] = (uint8_t)((v >> 40) & 0xffu);
	t[6] = (uint8_t)((v >> 48) & 0xffu);
	t[7] = (uint8_t)((v >> 56) & 0xffu);
	buf_put(b, t, 8);
}

static inline void
patch_u32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)(v & 0xffu);
	p[1] = (uint8_t)((v >> 8) & 0xffu);
	p[2] = (uint8_t)((v >> 16) & 0xffu);
	p[3] = (uint8_t)((v >> 24) & 0xffu);
}

static uint64_t
align_up(uint64_t v, uint64_t a)
{
	if (a <= 1)
		return v;
	return (v + a - 1) & ~(a - 1);
}

static int
add_sec(const char *name, uint32_t type, uint64_t flags, uint64_t align, int is_nobits)
{
	if (E0.nsecs == E0.cap_secs) {
		E0.cap_secs = E0.cap_secs ? E0.cap_secs * 2 : 16;
		E0.secs = realloc(E0.secs, E0.cap_secs * sizeof *E0.secs);
		if (!E0.secs)
			die("elf: out of memory");
	}
	Sec *s = &E0.secs[E0.nsecs];
	memset(s, 0, sizeof *s);
	size_t nlen = strlen(name) + 1;
	s->name = emalloc(nlen);
	memcpy(s->name, name, nlen);
	s->type = type;
	s->flags = flags;
	s->align = align ? align : 1;
	s->is_nobits = is_nobits;
	s->coff_comdat_sym = -1;
	s->coff_assoc_sec = -1;
	return (int)(E0.nsecs++);
}

static void
make_subsec_name(char *dst, size_t cap, const char *prefix, const char *raw)
{
	size_t plen = strlen(prefix);
	if (plen + 1 >= cap) {
		dst[0] = '\0';
		return;
	}
	memcpy(dst, prefix, plen);
	const char *p = raw;
	size_t rlen = strlen(raw);
	if (rlen >= 2 && p[0] == '"' && p[rlen - 1] == '"') {
		p++;
		rlen -= 2;
	}
	size_t avail = cap - plen - 1;
	if (rlen > avail)
		rlen = avail;
	memcpy(dst + plen, p, rlen);
	dst[plen + rlen] = '\0';
}

static uint64_t
sec_size(const Sec *s)
{
	return s->is_nobits ? s->nb_size : (uint64_t)s->buf.len;
}

static void
emit_nops(Buf *b, size_t n)
{
	static const uint8_t nop1[] = { 0x90 };
	static const uint8_t nop2[] = { 0x66, 0x90 };
	static const uint8_t nop3[] = { 0x0f, 0x1f, 0x00 };
	static const uint8_t nop4[] = { 0x0f, 0x1f, 0x40, 0x00 };
	static const uint8_t nop5[] = { 0x0f, 0x1f, 0x44, 0x00, 0x00 };
	static const uint8_t nop6[] = { 0x66, 0x0f, 0x1f, 0x44, 0x00, 0x00 };
	static const uint8_t nop7[] = { 0x0f, 0x1f, 0x80, 0x00, 0x00, 0x00, 0x00 };
	static const uint8_t nop8[] = { 0x0f, 0x1f, 0x84, 0x00, 0x00, 0x00, 0x00, 0x00 };
	static const uint8_t nop9[] = { 0x66, 0x0f, 0x1f, 0x84, 0x00, 0x00, 0x00, 0x00, 0x00 };
	static const uint8_t *const nops[10] = {
		NULL, nop1, nop2, nop3, nop4, nop5, nop6, nop7, nop8, nop9
	};
	buf_reserve(b, n);
	while (n > 0) {
		size_t k = n > 9 ? 9 : n;
		memcpy(b->data + b->len, nops[k], k);
		b->len += k;
		n -= k;
	}
}

static void
sec_align(int sec_idx, uint64_t align_bytes)
{
	Sec *s = &E0.secs[sec_idx];
	if (align_bytes <= 1)
		return;
	/* Round align_bytes up to power of two if needed */
	uint64_t a = 1;
	while (a < align_bytes && a < (1ULL << 20))
		a <<= 1;
	if (a > s->align)
		s->align = a;
	uint64_t cur = sec_size(s);
	uint64_t nxt = align_up(cur, a);
	if (nxt > cur) {
		if (s->is_nobits) {
			s->nb_size = nxt;
		} else if ((s->flags & SHF_EXECINSTR) || (s->coff_flags & IMAGE_SCN_MEM_EXECUTE)) {
			emit_nops(&s->buf, (size_t)(nxt - cur));
		} else {
			buf_put_zeros(&s->buf, (size_t)(nxt - cur));
		}
	}
}

static void
sec_add_reloc(int sec_idx, uint64_t offset, uint32_t sym_idx, uint32_t type, int64_t addend)
{
	Sec *s = &E0.secs[sec_idx];
	if (s->nrelocs == s->cap_relocs) {
		s->cap_relocs = s->cap_relocs ? s->cap_relocs * 2 : 64;
		s->relocs = realloc(s->relocs, s->cap_relocs * sizeof *s->relocs);
		if (!s->relocs)
			die("elf: out of memory");
	}
	Reloc *r = &s->relocs[s->nrelocs++];
	/* Only S + A relocations stay exact when `ld -r` moves a literal away
	 * from offset 0 of a merged section; GOT, PLT and TLS forms resolve the
	 * symbol itself and keep its name. */
	if (!E0.is_coff && type != R_X86_64_64 && type != R_X86_64_PC32 &&
	    type != R_X86_64_32 && type != R_X86_64_32S)
		E0.syms[sym_idx].keep_name = 1;
	r->offset = offset;
	r->sym_idx = sym_idx;
	r->type = type;
	r->addend = addend;
	r->is_sec_rel = 0;
	r->is_direct_call = 0;
}

static void
sec_add_sec_reloc(int sec_idx, uint64_t offset, int target_sec_idx, uint32_t type)
{
	Sec *s = &E0.secs[sec_idx];
	if (s->nrelocs == s->cap_relocs) {
		s->cap_relocs = s->cap_relocs ? s->cap_relocs * 2 : 16;
		s->relocs = realloc(s->relocs, s->cap_relocs * sizeof *s->relocs);
		if (!s->relocs)
			die("coff: out of memory");
	}
	Reloc *r = &s->relocs[s->nrelocs++];
	r->offset = offset;
	r->sym_idx = (uint32_t)target_sec_idx;
	r->type = type;
	r->addend = 0;
	r->is_sec_rel = 1;
	r->is_direct_call = 0;
}

/* ---- Symbol table ---- */

static uint32_t
fnv1a(const char *s)
{
	uint32_t h = 2166136261u;
	for (; *s; s++) {
		h ^= (uint8_t)*s;
		h *= 16777619u;
	}
	return h;
}

static void
sym_ht_rehash(size_t ncap)
{
	uint32_t *nt = calloc(ncap, sizeof *nt);
	if (!nt)
		die("elf: out of memory");
	size_t mask = ncap - 1;
	for (size_t i = 0; i < E0.nsyms; i++) {
		if (E0.syms[i].is_priv)
			continue;
		size_t sl = E0.syms[i].hash & mask;
		while (nt[sl] != 0)
			sl = (sl + 1) & mask;
		nt[sl] = (uint32_t)(i + 1);
	}
	free(E0.sym_ht);
	E0.sym_ht = nt;
	E0.sym_ht_cap = ncap;
}

static uint32_t
sym_intern(const char *name)
{
	if (E0.sym_ht_cap == 0)
		sym_ht_rehash(4096);
	else if ((E0.nsyms + 1) * 2 > E0.sym_ht_cap)
		sym_ht_rehash(E0.sym_ht_cap * 2);

	size_t mask = E0.sym_ht_cap - 1;
	uint32_t h = fnv1a(name);
	size_t sl = h & mask;
	while (E0.sym_ht[sl] != 0) {
		uint32_t idx = E0.sym_ht[sl] - 1;
		if (E0.syms[idx].hash == h && strcmp(E0.syms[idx].name, name) == 0)
			return idx;
		sl = (sl + 1) & mask;
	}

	if (E0.nsyms == E0.cap_syms) {
		E0.cap_syms = E0.cap_syms ? E0.cap_syms * 2 : 1024;
		E0.syms = realloc(E0.syms, E0.cap_syms * sizeof *E0.syms);
		if (!E0.syms)
			die("elf: out of memory");
	}
	uint32_t idx = (uint32_t)E0.nsyms++;
	SymEnt *e = &E0.syms[idx];
	memset(e, 0, sizeof *e);
	size_t nlen = strlen(name) + 1;
	e->name = emalloc(nlen);
	memcpy(e->name, name, nlen);
	e->hash = h;
	e->sec_idx = -1;
	e->st_type = STT_NOTYPE;
	E0.sym_ht[sl] = idx + 1;
	return idx;
}

static char *
format_elf_sym(const char *raw, char *buf, size_t bufsz)
{
	size_t len = strlen(raw);
	if (len >= 2 && raw[0] == '"' && raw[len - 1] == '"') {
		size_t inner = len - 2;
		if (inner + 1 > bufsz)
			die("elf: symbol name too long: %s", raw);
		memcpy(buf, raw + 1, inner);
		buf[inner] = '\0';
	} else {
		size_t plen = strlen(T.assym);
		if (plen + len + 1 > bufsz)
			die("elf: symbol name too long: %s", raw);
		memcpy(buf, T.assym, plen);
		memcpy(buf + plen, raw, len);
		buf[plen + len] = '\0';
	}
	return buf;
}

static uint32_t
sym_ref_qbe(const char *raw)
{
	char buf[1024];
	return sym_intern(format_elf_sym(raw, buf, sizeof buf));
}

static uint32_t
sym_priv_get(int hid, const char *raw)
{
	assert(hid >= 0 && hid < 6);
	if (E0.priv_syms[hid] != 0)
		return E0.priv_syms[hid] - 1;
	char buf[1024];
	const char *name = format_elf_sym(raw, buf, sizeof buf);
	if (E0.nsyms == E0.cap_syms) {
		E0.cap_syms = E0.cap_syms ? E0.cap_syms * 2 : 1024;
		E0.syms = realloc(E0.syms, E0.cap_syms * sizeof *E0.syms);
		if (!E0.syms)
			die("elf: out of memory");
	}
	uint32_t idx = (uint32_t)E0.nsyms++;
	SymEnt *e = &E0.syms[idx];
	memset(e, 0, sizeof *e);
	size_t nlen = strlen(name) + 1;
	e->name = emalloc(nlen);
	memcpy(e->name, name, nlen);
	e->sec_idx = -1;
	e->st_type = STT_NOTYPE;
	e->is_priv = 1;
	E0.priv_syms[hid] = idx + 1;
	return idx;
}

static uint32_t
sym_define(const char *raw, int sec_idx, uint64_t offset, int is_export, uint8_t st_type)
{
	uint32_t idx = sym_ref_qbe(raw);
	SymEnt *e = &E0.syms[idx];
	e->defined = 1;
	e->is_common = 0;
	e->sec_idx = sec_idx;
	e->offset = offset;
	e->st_type = st_type;
	if (sec_idx >= 0)
		E0.secs[sec_idx].has_sym = 1;
	if (is_export)
		e->is_export = 1;
	return idx;
}

/* ---- x86_64 register encoding ---- */

static const uint8_t gpr_hw[XMM15 + 1] = {
	[RAX] = 0,  [RCX] = 1,  [RDX] = 2,  [RBX] = 3,
	[RSP] = 4,  [RBP] = 5,  [RSI] = 6,  [RDI] = 7,
	[R8 ] = 8,  [R9 ] = 9,  [R10] = 10, [R11] = 11,
	[R12] = 12, [R13] = 13, [R14] = 14, [R15] = 15,
};

static inline uint8_t
hw_reg(int r)
{
	if (r >= XMM0 && r <= XMM15)
		return (uint8_t)(r - XMM0);
	if (r >= RAX && r <= RSP)
		return gpr_hw[r];
	die("elf: invalid register %d", r);
}

static inline int
is_xmm(int r)
{
	return r >= XMM0 && r <= XMM15;
}

static inline Buf *
text_buf(void)
{
	return &E0.secs[E0.cur_text_sec].buf;
}

static inline uint32_t
text_pos(void)
{
	size_t len = E0.secs[E0.cur_text_sec].buf.len;
	if (len > UINT32_MAX)
		die("elf: .text section exceeds 4GiB");
	return (uint32_t)len;
}

static inline void
emit_u8(uint8_t b)
{
	buf_put_u8(text_buf(), b);
}

static inline void
emit_u16(uint16_t v)
{
	buf_put_u16(text_buf(), v);
}

static inline void
emit_u32(uint32_t v)
{
	buf_put_u32(text_buf(), v);
}

static inline void
emit_u64(uint64_t v)
{
	buf_put_u64(text_buf(), v);
}

/* x86_64 condition codes (for jcc, setcc, cmovcc) */
enum {
	CC_O  = 0x0, CC_NO = 0x1,
	CC_B  = 0x2, CC_AE = 0x3,
	CC_Z  = 0x4, CC_NZ = 0x5,
	CC_BE = 0x6, CC_A  = 0x7,
	CC_S  = 0x8, CC_NS = 0x9,
	CC_P  = 0xa, CC_NP = 0xb,
	CC_L  = 0xc, CC_GE = 0xd,
	CC_LE = 0xe, CC_G  = 0xf,
};

static const uint8_t cmp_cc[NCmp][2] = {
	[Ciule]      = { CC_BE, CC_A  },
	[Ciult]      = { CC_B,  CC_AE },
	[Cisle]      = { CC_LE, CC_G  },
	[Cislt]      = { CC_L,  CC_GE },
	[Cisgt]      = { CC_G,  CC_LE },
	[Cisge]      = { CC_GE, CC_L  },
	[Ciugt]      = { CC_A,  CC_BE },
	[Ciuge]      = { CC_AE, CC_B  },
	[Cieq]       = { CC_Z,  CC_NZ },
	[Cine]       = { CC_NZ, CC_Z  },
	[NCmpI+Cfeq] = { CC_Z,  CC_NZ },
	[NCmpI+Cfne] = { CC_NZ, CC_Z  },
	[NCmpI+Cfgt] = { CC_A,  CC_BE },
	[NCmpI+Cfge] = { CC_AE, CC_B  },
	[NCmpI+Cfo]  = { CC_NP, CC_P  },
	[NCmpI+Cfuo] = { CC_P,  CC_NP },
};

/* ---- Function emission state ---- */

typedef struct {
	uint8_t  off;     /* byte offset from function start (<= 255) */
	uint8_t  kind;    /* UWOP_* */
	uint8_t  reg;     /* hw GPR or XMM index */
	uint64_t val;     /* frame alloc size or xmm save offset */
} WinUnwindOp;

typedef struct {
	Fn *fn;
	int fp;
	uint64_t fsz;
	int nclob;
	BrFixup *fixups;
	size_t nfixups;
	size_t cap_fixups;
	JtblFixup *jtfixups;
	size_t njtfixups;
	size_t cap_jtfixups;
	int grouped_cvt;
	uint32_t fus_start, fus_end; /* last candidate for macro-fusion */
	/* amd64_win frame & SEH state */
	bits xmm_save;
	int nxmm;
	uint64_t locsz;
	int framed;
	uint64_t fn_start;
	uint32_t prolog_end;
	WinUnwindOp uops[32];
	int nuops;
} EF;

static void
ef_add_fixup(EF *e, uint32_t disp_off, uint32_t next_pc, uint32_t target_bid,
             uint8_t is_cond, uint8_t cc)
{
	if (e->nfixups == e->cap_fixups) {
		e->cap_fixups = e->cap_fixups ? e->cap_fixups * 2 : 64;
		e->fixups = realloc(e->fixups, e->cap_fixups * sizeof *e->fixups);
		if (!e->fixups)
			die("elf: out of memory");
	}
	BrFixup *f = &e->fixups[e->nfixups++];
	f->disp_off = disp_off;
	f->next_pc = next_pc;
	f->target_bid = target_bid;
	f->is_cond = is_cond;
	f->cc = cc;
	f->guard_len = f->pad = 0;
}

static void
ef_add_jtfixup(EF *e, uint32_t entry_off, uint32_t tbl_base_off, uint32_t target_bid)
{
	if (e->njtfixups == e->cap_jtfixups) {
		e->cap_jtfixups = e->cap_jtfixups ? e->cap_jtfixups * 2 : 64;
		e->jtfixups = realloc(e->jtfixups, e->cap_jtfixups * sizeof *e->jtfixups);
		if (!e->jtfixups)
			die("elf: out of memory");
	}
	JtblFixup *f = &e->jtfixups[e->njtfixups++];
	f->entry_off = entry_off;
	f->tbl_base_off = tbl_base_off;
	f->target_bid = target_bid;
}

static int64_t
slot(Ref r, EF *e)
{
	int64_t s = rsval(r);
	assert(s <= e->fn->slot);
	if (E0.is_coff) {
		if (s < 0)
			return 4LL * -s - 8LL + (int64_t)e->fsz
				+ 8LL * ((int64_t)e->nclob + (e->fp == RBP));
		return 4LL * s;
	}
	if (s < 0) {
		if (e->fp == RSP)
			return 4LL * -s - 8LL + (int64_t)e->fsz + (int64_t)e->nclob * 8LL;
		else
			return 4LL * -s;
	} else if (e->fp == RSP) {
		return 4LL * s + (int64_t)e->nclob * 8LL;
	} else if (e->fn->vararg) {
		return -176LL + -4LL * ((int64_t)e->fn->slot - s);
	} else {
		return -4LL * ((int64_t)e->fn->slot - s);
	}
}

static void
sysv_framesz(EF *e)
{
	uint64_t i, o, f;

	o = 0;
	if (!e->fn->leaf) {
		for (i = 0, o = 0; i < NCLR_SYSV; i++)
			o ^= e->fn->reg >> amd64_sysv_rclob[i];
		o &= 1;
	}
	f = (uint64_t)e->fn->slot;
	f = (f + 3) & ~(uint64_t)3;
	if (f > 0 && e->fp == RSP && e->fn->salign == 4)
		f += 2;
	e->fsz = 4 * f + 8 * o + 176 * (uint64_t)e->fn->vararg;
}

/* ---- Unified x86_64 Operand & ModRM/SIB/REX Encoder ---- */

typedef struct {
	int is_mem;
	uint8_t reg;       /* if !is_mem: hw reg 0..15 */
	/* if is_mem: */
	int base;          /* -1 if none, else 0..15 */
	int index;         /* -1 if none, else 0..15 */
	int scale;         /* 1, 2, 4, 8 */
	int64_t disp;
	uint32_t sym;      /* SYM_NONE if none */
	uint32_t rel_type; /* R_X86_64_* */
	int is_rip;
	int seg_fs;
} RmOp;

static RmOp
rm_reg(uint8_t r)
{
	RmOp o;
	memset(&o, 0, sizeof o);
	o.is_mem = 0;
	o.reg = r;
	o.base = -1;
	o.index = -1;
	o.sym = SYM_NONE;
	return o;
}

static RmOp
rm_base_disp(int base, int64_t disp)
{
	RmOp o;
	memset(&o, 0, sizeof o);
	o.is_mem = 1;
	o.base = base;
	o.index = -1;
	o.scale = 1;
	o.disp = disp;
	o.sym = SYM_NONE;
	return o;
}

static RmOp
rm_rip_sym(uint32_t sym, uint32_t rel_type, int64_t disp)
{
	RmOp o;
	memset(&o, 0, sizeof o);
	o.is_mem = 1;
	o.base = -1;
	o.index = -1;
	o.scale = 1;
	o.disp = disp;
	o.sym = sym;
	o.rel_type = rel_type;
	o.is_rip = 1;
	return o;
}

static RmOp
ref_to_rm(Ref r, int as_mem, EF *e)
{
	RmOp o;
	memset(&o, 0, sizeof o);
	o.base = -1;
	o.index = -1;
	o.scale = 1;
	o.sym = SYM_NONE;

	switch (rtype(r)) {
	case RTmp:
		assert(isreg(r));
		if (as_mem) {
			o.is_mem = 1;
			o.base = (int)hw_reg(r.val);
		} else {
			o.is_mem = 0;
			o.reg = hw_reg(r.val);
		}
		return o;
	case RSlot:
		o.is_mem = 1;
		o.base = (int)hw_reg(e->fp);
		o.disp = slot(r, e);
		if (o.disp < INT32_MIN || o.disp > INT32_MAX)
			die("elf: stack slot displacement out of disp32 range");
		return o;
	case RMem: {
		Addr a = e->fn->mem[r.val];
		Con off;
		if (rtype(a.base) == RSlot) {
			int64_t so = slot(a.base, e);
			int64_t cur = (a.offset.type == CUndef) ? 0 : a.offset.bits.i;
			if (so < INT32_MIN || so > INT32_MAX
			|| cur < INT32_MIN || cur > INT32_MAX
			|| cur + so < INT32_MIN || cur + so > INT32_MAX)
				die("elf: stack displacement out of disp32 range");
			off.type = CBits;
			off.bits.i = so;
			addcon(&a.offset, &off, 1);
			a.base = TMP(e->fp);
		}
		o.is_mem = 1;
		if (!req(a.base, R)) {
			assert(isreg(a.base));
			o.base = (int)hw_reg(a.base.val);
		}
		if (!req(a.index, R)) {
			assert(isreg(a.index));
			o.index = (int)hw_reg(a.index.val);
			o.scale = a.scale ? a.scale : 1;
		}
		if (a.offset.type == CBits) {
			o.disp = a.offset.bits.i;
		} else if (a.offset.type == CAddr) {
			o.sym = sym_ref_qbe(str(a.offset.sym.id));
			o.disp = a.offset.bits.i;
			if (E0.is_coff) {
				if (a.offset.sym.type & SThr)
					die("coff: thread-local unsupported on amd64_win");
				if (o.base == -1 && o.index == -1) {
					o.is_rip = 1;
					o.rel_type = IMAGE_REL_AMD64_REL32;
				} else {
					o.rel_type = IMAGE_REL_AMD64_ADDR32;
				}
			} else if (a.offset.sym.type == SThr) {
				o.seg_fs = 1;
				o.rel_type = R_X86_64_TPOFF32;
			} else if (o.base == -1 && o.index == -1) {
				o.is_rip = 1;
				o.rel_type = R_X86_64_PC32;
			} else {
				o.rel_type = R_X86_64_32S;
			}
		}
		return o;
	}
	case RCon: {
		Con *c = &e->fn->con[r.val];
		assert(as_mem);
		o.is_mem = 1;
		if (c->type == CAddr) {
			o.sym = sym_ref_qbe(str(c->sym.id));
			o.disp = c->bits.i;
			if (E0.is_coff) {
				if (c->sym.type & SThr)
					die("coff: thread-local unsupported on amd64_win");
				o.is_rip = 1;
				o.rel_type = IMAGE_REL_AMD64_REL32;
			} else if (c->sym.type == SThr) {
				o.seg_fs = 1;
				o.rel_type = R_X86_64_TPOFF32;
			} else {
				o.is_rip = 1;
				o.rel_type = R_X86_64_PC32;
			}
		} else if (c->type == CBits) {
			o.disp = c->bits.i;
		} else {
			die("elf: invalid memory constant");
		}
		return o;
	}
	default:
		die("elf: invalid ref type %d for rm operand", rtype(r));
	}
}

static inline uint8_t
scale_bits(int sc)
{
	switch (sc) {
	case 1: return 0;
	case 2: return 1;
	case 4: return 2;
	case 8: return 3;
	default: die("elf: invalid SIB scale %d", sc);
	}
}

/*
 * Emit a complete x86_64 ModRM instruction:
 *   [seg_fs] [pfx] [REX] [op0] [op1 if op1>=0] [ModRM] [SIB] [disp] [imm]
 * imm_bytes: 0, 1, 2, or 4 (for RIP-relative addend adjustment).
 * force_rex: set 1 when an 8-bit register operand is SPL/BPL/SIL/DIL (4..7).
 */
static void
emit_modrm(uint8_t pfx, int rex_w, int force_rex,
           uint8_t op0, int op1, uint8_t reg_field, RmOp rm,
           int imm_bytes, uint64_t imm_val)
{
	uint8_t rex = 0;

	if (rm.is_mem && rm.index == 4 && rm.scale == 1 && rm.base != -1 && rm.base != 4) {
		int tmp = rm.base;
		rm.base = rm.index;
		rm.index = tmp;
	}
	if (rm.is_mem && rm.index == 4 && rm.scale == 1 && rm.base == -1) {
		rm.base = 4;
		rm.index = -1;
	}

	if (rex_w)
		rex |= 0x08;
	if (reg_field & 8)
		rex |= 0x04;
	if (!rm.is_mem) {
		if (rm.reg & 8)
			rex |= 0x01;
	} else {
		if (rm.index >= 0 && (rm.index & 8))
			rex |= 0x02;
		if (rm.base >= 0 && (rm.base & 8))
			rex |= 0x01;
	}

	if (rm.is_mem && rm.seg_fs)
		emit_u8(0x64);
	if (pfx)
		emit_u8(pfx);
	if (rex || force_rex)
		emit_u8((uint8_t)(0x40u | rex));

	emit_u8(op0);
	if (op1 >= 0)
		emit_u8((uint8_t)op1);

	uint8_t reg_lo = reg_field & 7u;

	if (!rm.is_mem) {
		emit_u8((uint8_t)(0xc0u | (reg_lo << 3) | (rm.reg & 7u)));
	} else if (rm.is_rip) {
		emit_u8((uint8_t)((reg_lo << 3) | 5u));
		uint32_t disp_off = text_pos();
		if (rm.sym != SYM_NONE) {
			if (E0.is_coff) {
				int64_t inp = rm.disp - imm_bytes;
				if (inp < INT32_MIN || inp > INT32_MAX)
					die("coff: rip-relative displacement out of range");
				sec_add_reloc(E0.cur_text_sec, disp_off, rm.sym, rm.rel_type, 0);
				emit_u32((uint32_t)(int32_t)inp);
			} else {
				sec_add_reloc(E0.cur_text_sec, disp_off, rm.sym, rm.rel_type,
					rm.disp - 4 - imm_bytes);
				emit_u32(0);
			}
		} else {
			if (rm.disp < INT32_MIN || rm.disp > INT32_MAX)
				die("elf: disp32 overflow");
			emit_u32((uint32_t)(int32_t)rm.disp);
		}
	} else if (rm.base < 0 && rm.index < 0) {
		/* Absolute [disp32] via SIB 0x25 */
		emit_u8((uint8_t)((reg_lo << 3) | 4u));
		emit_u8(0x25);
		uint32_t disp_off = text_pos();
		if (rm.sym != SYM_NONE) {
			if (E0.is_coff) {
				if (rm.disp < INT32_MIN || rm.disp > INT32_MAX)
					die("coff: disp32 overflow");
				sec_add_reloc(E0.cur_text_sec, disp_off, rm.sym, rm.rel_type, 0);
				emit_u32((uint32_t)(int32_t)rm.disp);
			} else {
				sec_add_reloc(E0.cur_text_sec, disp_off, rm.sym, rm.rel_type, rm.disp);
				emit_u32(0);
			}
		} else {
			if (rm.disp < INT32_MIN || rm.disp > INT32_MAX)
				die("elf: disp32 overflow");
			emit_u32((uint32_t)(int32_t)rm.disp);
		}
	} else if (rm.base < 0 && rm.index >= 0) {
		/* [index*scale + disp32] */
		assert((rm.index & 7) != 4 || (rm.index >= 8));
		emit_u8((uint8_t)((reg_lo << 3) | 4u));
		emit_u8((uint8_t)((scale_bits(rm.scale) << 6) | ((rm.index & 7) << 3) | 5u));
		uint32_t disp_off = text_pos();
		if (rm.sym != SYM_NONE) {
			if (E0.is_coff) {
				if (rm.disp < INT32_MIN || rm.disp > INT32_MAX)
					die("coff: disp32 overflow");
				sec_add_reloc(E0.cur_text_sec, disp_off, rm.sym, rm.rel_type, 0);
				emit_u32((uint32_t)(int32_t)rm.disp);
			} else {
				sec_add_reloc(E0.cur_text_sec, disp_off, rm.sym, rm.rel_type, rm.disp);
				emit_u32(0);
			}
		} else {
			if (rm.disp < INT32_MIN || rm.disp > INT32_MAX)
				die("elf: disp32 overflow");
			emit_u32((uint32_t)(int32_t)rm.disp);
		}
	} else {
		/* base >= 0 */
		uint8_t base_lo = (uint8_t)(rm.base & 7);
		int need_sib = (rm.index >= 0) || (base_lo == 4);
		int mod;
		if (rm.sym != SYM_NONE || rm.disp < -128 || rm.disp > 127)
			mod = 2;
		else if (rm.disp != 0 || base_lo == 5)
			mod = 1;
		else
			mod = 0;

		emit_u8((uint8_t)((mod << 6) | (reg_lo << 3) | (need_sib ? 4u : base_lo)));
		if (need_sib) {
			uint8_t idx_lo = (rm.index >= 0) ? (uint8_t)(rm.index & 7) : 4u;
			uint8_t ss = (rm.index >= 0) ? scale_bits(rm.scale) : 0u;
			emit_u8((uint8_t)((ss << 6) | (idx_lo << 3) | base_lo));
		}
		if (mod == 1) {
			emit_u8((uint8_t)(int8_t)rm.disp);
		} else if (mod == 2) {
			uint32_t disp_off = text_pos();
			if (rm.sym != SYM_NONE) {
				if (E0.is_coff) {
					if (rm.disp < INT32_MIN || rm.disp > INT32_MAX)
						die("coff: disp32 overflow");
					sec_add_reloc(E0.cur_text_sec, disp_off, rm.sym, rm.rel_type, 0);
					emit_u32((uint32_t)(int32_t)rm.disp);
				} else {
					sec_add_reloc(E0.cur_text_sec, disp_off, rm.sym, rm.rel_type, rm.disp);
					emit_u32(0);
				}
			} else {
				if (rm.disp < INT32_MIN || rm.disp > INT32_MAX)
					die("elf: disp32 overflow");
				emit_u32((uint32_t)(int32_t)rm.disp);
			}
		}
	}

	switch (imm_bytes) {
	case 0: break;
	case 1: emit_u8((uint8_t)imm_val); break;
	case 2: emit_u16((uint16_t)imm_val); break;
	case 4: emit_u32((uint32_t)imm_val); break;
	default: die("elf: invalid imm_bytes %d", imm_bytes);
	}
}

static inline int
needs_byte_rex(uint8_t r)
{
	return r >= 4 && r <= 7;
}

static inline int
fits_i8(int64_t v)
{
	return v >= -128 && v <= 127;
}

static inline int
fits_i32(int64_t v)
{
	return v >= INT32_MIN && v <= INT32_MAX;
}

/* ---- Instruction encoding helpers ---- */

static void
enc_push_reg(uint8_t r)
{
	if (r & 8)
		emit_u8(0x41);
	emit_u8((uint8_t)(0x50u + (r & 7u)));
}

static void
enc_pop_reg(uint8_t r)
{
	if (r & 8)
		emit_u8(0x41);
	emit_u8((uint8_t)(0x58u + (r & 7u)));
}

static void
enc_alu_imm(int is64, uint8_t grp, RmOp dst, int64_t imm)
{
	if (!is64)
		imm = (int64_t)(int32_t)(uint32_t)imm;
	if (fits_i8(imm)) {
		emit_modrm(0, is64, 0, 0x83, -1, grp, dst, 1, (uint64_t)imm);
	} else {
		assert(fits_i32(imm));
		if (!dst.is_mem && dst.reg == 0) {
			if (is64)
				emit_u8(0x48);
			emit_u8((uint8_t)(grp * 8u + 5u));
			emit_u32((uint32_t)imm);
		} else {
			emit_modrm(0, is64, 0, 0x81, -1, grp, dst, 4, (uint64_t)imm);
		}
	}
}

static void
enc_alu_op(int is64, uint8_t grp, Ref src, Ref dst, EF *e)
{
	/* Record the actual ALU instruction after any two-address setup. */
	uint32_t start = text_pos();
	RmOp d = ref_to_rm(dst, 0, e);
	if (rtype(src) == RCon) {
		Con *c = &e->fn->con[src.val];
		assert(c->type == CBits);
		enc_alu_imm(is64, grp, d, c->bits.i);
	} else {
		RmOp s = ref_to_rm(src, 0, e);
		if (!s.is_mem) {
			/* op r -> r/m */
			emit_modrm(0, is64, 0, (uint8_t)(grp * 8u + 1u), -1, s.reg, d, 0, 0);
		} else {
			/* op m -> r */
			assert(!d.is_mem);
			emit_modrm(0, is64, 0, (uint8_t)(grp * 8u + 3u), -1, d.reg, s, 0, 0);
		}
	}
	if (grp == 0 || grp == 4 || grp == 5 || grp == 7) {
		e->fus_start = start;
		e->fus_end = text_pos();
	}
}

static void
enc_mov_imm_reg(int is64, uint8_t r, int64_t val)
{
	if (!is64) {
		if (r & 8)
			emit_u8(0x41);
		emit_u8((uint8_t)(0xb8u + (r & 7u)));
		emit_u32((uint32_t)val);
	} else if (val >= 0 && val <= (int64_t)UINT32_MAX) {
		/* movl $val32, %r32d zero-extends to 64-bit */
		if (r & 8)
			emit_u8(0x41);
		emit_u8((uint8_t)(0xb8u + (r & 7u)));
		emit_u32((uint32_t)val);
	} else if (fits_i32(val)) {
		emit_modrm(0, 1, 0, 0xc7, -1, 0, rm_reg(r), 4, (uint64_t)val);
	} else {
		/* movabsq $imm64, %r64 */
		emit_u8((uint8_t)(0x48u | ((r & 8) ? 1u : 0u)));
		emit_u8((uint8_t)(0xb8u + (r & 7u)));
		emit_u64((uint64_t)val);
	}
}

static void
enc_sse_bin(int cls, uint8_t op1, Ref src, Ref dst, EF *e)
{
	uint8_t pfx = (cls == Kd) ? 0xf2 : 0xf3;
	RmOp d = ref_to_rm(dst, 0, e);
	RmOp s = ref_to_rm(src, 0, e);
	assert(!d.is_mem);
	emit_modrm(pfx, 0, 0, 0x0f, op1, d.reg, s, 0, 0);
}

static void emitins(Ins i, EF *e);

static void
emitcopy(Ref r1, Ref r2, int k, EF *e)
{
	Ins icp;
	icp.op = Ocopy;
	icp.arg[0] = r2;
	icp.arg[1] = R;
	icp.to = r1;
	icp.cls = k;
	emitins(icp, e);
}

static void
enc_two_addr(int commutes, Ins *i, EF *e)
{
	if (commutes && req(i->arg[1], i->to)) {
		Ref r = i->arg[0];
		i->arg[0] = i->arg[1];
		i->arg[1] = r;
	}
	assert((!req(i->arg[1], i->to) || req(i->arg[0], i->to)) &&
		"elf: cannot convert to 2-address");
	emitcopy(i->to, i->arg[0], i->cls, e);
}

static const uint64_t negmask[4] = {
	[Ks] = 0x80000000ULL,
	[Kd] = 0x8000000000000000ULL,
};

static void
emitins(Ins i, EF *e)
{
	int is64 = KWIDE(i.cls);
	int isfp = KBASE(i.cls);

	switch (i.op) {
	case Onop:
	case Odbgloc:
		break;

	case Oadd:
		enc_two_addr(1, &i, e);
		if (isfp)
			enc_sse_bin(i.cls, 0x58, i.arg[1], i.to, e);
		else
			enc_alu_op(is64, 0, i.arg[1], i.to, e);
		break;

	case Osub:
		if (req(i.to, i.arg[1]) && !req(i.arg[0], i.to)) {
			Ins ineg = { .op = Oneg, .cls = i.cls, .to = i.to, .arg = { i.to, R } };
			emitins(ineg, e);
			if (isfp)
				enc_sse_bin(i.cls, 0x58, i.arg[0], i.to, e);
			else
				enc_alu_op(is64, 0, i.arg[0], i.to, e);
			break;
		}
		enc_two_addr(0, &i, e);
		if (isfp)
			enc_sse_bin(i.cls, 0x5c, i.arg[1], i.to, e);
		else
			enc_alu_op(is64, 5, i.arg[1], i.to, e);
		break;

	case Oneg:
		if (!req(i.to, i.arg[0]))
			emitcopy(i.to, i.arg[0], i.cls, e);
		if (!isfp) {
			RmOp d = ref_to_rm(i.to, 0, e);
			emit_modrm(0, is64, 0, 0xf7, -1, 3, d, 0, 0);
		} else {
			int id = stashbits(negmask[i.cls], 16);
			char sbuf[32];
			snprintf(sbuf, sizeof sbuf, "%sfp%d", T.asloc, id);
			uint32_t sym = sym_intern(sbuf);
			RmOp mem = rm_rip_sym(sym, E0.is_coff ? IMAGE_REL_AMD64_REL32 : R_X86_64_PC32, 0);
			assert(isreg(i.to));
			uint8_t pfx = (i.cls == Kd) ? 0x66 : 0x00;
			emit_modrm(pfx, 0, 0, 0x0f, 0x57, hw_reg(i.to.val), mem, 0, 0);
		}
		break;

	case Oand:
		enc_two_addr(1, &i, e);
		enc_alu_op(is64, 4, i.arg[1], i.to, e);
		break;

	case Oor:
		enc_two_addr(1, &i, e);
		enc_alu_op(is64, 1, i.arg[1], i.to, e);
		break;

	case Oxor:
		enc_two_addr(1, &i, e);
		enc_alu_op(is64, 6, i.arg[1], i.to, e);
		break;

	case Oshl:
	case Oshr:
	case Osar:
	case Oror: {
		uint8_t ext = (i.op == Oshl) ? 4 : (i.op == Oshr ? 5 : (i.op == Oror ? 1 : 7));
		enc_two_addr(0, &i, e);
		RmOp d = ref_to_rm(i.to, 0, e);
		if (rtype(i.arg[1]) == RCon) {
			Con *c = &e->fn->con[i.arg[1].val];
			assert(c->type == CBits);
			uint8_t cnt = (uint8_t)(c->bits.i & 0xff);
			if (cnt == 1)
				emit_modrm(0, is64, 0, 0xd1, -1, ext, d, 0, 0);
			else
				emit_modrm(0, is64, 0, 0xc1, -1, ext, d, 1, cnt);
		} else {
			assert(req(i.arg[1], TMP(RCX)));
			emit_modrm(0, is64, 0, 0xd3, -1, ext, d, 0, 0);
		}
		break;
	}

	case Omul:
		if (isfp) {
			enc_two_addr(1, &i, e);
			enc_sse_bin(i.cls, 0x59, i.arg[1], i.to, e);
			break;
		}
		if (rtype(i.arg[1]) == RCon) {
			Ref r = i.arg[0];
			i.arg[0] = i.arg[1];
			i.arg[1] = r;
		}
		if (rtype(i.arg[0]) == RCon && rtype(i.arg[1]) == RTmp && isreg(i.to)) {
			Con *c = &e->fn->con[i.arg[0].val];
			assert(c->type == CBits);
			int64_t v = is64 ? c->bits.i : (int64_t)(int32_t)(uint32_t)c->bits.i;
			RmOp s = ref_to_rm(i.arg[1], 0, e);
			uint8_t d = hw_reg(i.to.val);
			if (fits_i8(v))
				emit_modrm(0, is64, 0, 0x6b, -1, d, s, 1, (uint64_t)v);
			else {
				assert(fits_i32(v));
				emit_modrm(0, is64, 0, 0x69, -1, d, s, 4, (uint64_t)v);
			}
			break;
		}
		enc_two_addr(1, &i, e);
		assert(isreg(i.to));
		if (rtype(i.arg[1]) == RCon) {
			Con *c = &e->fn->con[i.arg[1].val];
			assert(c->type == CBits);
			int64_t v = is64 ? c->bits.i : (int64_t)(int32_t)(uint32_t)c->bits.i;
			uint8_t d = hw_reg(i.to.val);
			if (fits_i8(v))
				emit_modrm(0, is64, 0, 0x6b, -1, d, rm_reg(d), 1, (uint64_t)v);
			else {
				assert(fits_i32(v));
				emit_modrm(0, is64, 0, 0x69, -1, d, rm_reg(d), 4, (uint64_t)v);
			}
		} else {
			RmOp s = ref_to_rm(i.arg[1], 0, e);
			emit_modrm(0, is64, 0, 0x0f, 0xaf, hw_reg(i.to.val), s, 0, 0);
		}
		break;

	case Odiv:
		assert(isfp);
		if (req(i.to, i.arg[1])) {
			emitcopy(TMP(XMM15), i.to, i.cls, e);
			emitcopy(i.to, i.arg[0], i.cls, e);
			i.arg[0] = i.to;
			i.arg[1] = TMP(XMM15);
		}
		enc_two_addr(0, &i, e);
		enc_sse_bin(i.cls, 0x5e, i.arg[1], i.to, e);
		break;

	case Osign:
		if (is64)
			emit_u8(0x48);
		emit_u8(0x99);
		break;

	case Oxdiv:
	case Oxidiv: {
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		emit_modrm(0, is64, 0, 0xf7, -1, (i.op == Oxdiv) ? 6 : 7, s, 0, 0);
		break;
	}

	case Oximul: {
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		emit_modrm(0, is64, 0, 0xf7, -1, 5, s, 0, 0);
		break;
	}

	case Oxmul: {
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		emit_modrm(0, is64, 0, 0xf7, -1, 4, s, 0, 0);
		break;
	}

	case Obswap: {
		/* bswap r32/r64: [REX.W|REX.B] 0F C8+rd (2-address: copy the
		 * source first, a still-live source register stays intact). */
		uint8_t d;
		assert(isreg(i.to));
		if (!req(i.to, i.arg[0]))
			emitcopy(i.to, i.arg[0], i.cls, e);
		d = hw_reg(i.to.val);
		if (is64 || (d & 8))
			emit_u8((uint8_t)(0x40u | (is64 ? 0x08u : 0u) | (d >> 3)));
		emit_u8(0x0f);
		emit_u8((uint8_t)(0xc8u + (d & 7u)));
		break;
	}

	case Oxbsf:
	case Oxbsr: {
		/* bsf/bsr r, r/m: [REX.W] 0F BC/BD /r */
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		assert(isreg(i.to));
		emit_modrm(0, is64, 0, 0x0f, i.op == Oxbsf ? 0xbc : 0xbd, hw_reg(i.to.val), s, 0, 0);
		break;
	}

	case Ostorel:
	case Ostorew:
	case Ostoreh:
	case Ostoreb: {
		RmOp m = ref_to_rm(i.arg[1], 1, e);
		if (rtype(i.arg[0]) == RCon) {
			Con *c = &e->fn->con[i.arg[0].val];
			assert(c->type == CBits);
			switch (i.op) {
			case Ostorel:
				assert(fits_i32(c->bits.i));
				emit_modrm(0, 1, 0, 0xc7, -1, 0, m, 4, (uint64_t)c->bits.i);
				break;
			case Ostorew:
				emit_modrm(0, 0, 0, 0xc7, -1, 0, m, 4, (uint64_t)c->bits.i);
				break;
			case Ostoreh:
				emit_modrm(0x66, 0, 0, 0xc7, -1, 0, m, 2, (uint64_t)c->bits.i);
				break;
			case Ostoreb:
				emit_modrm(0, 0, 0, 0xc6, -1, 0, m, 1, (uint64_t)c->bits.i);
				break;
			}
		} else {
			assert(isreg(i.arg[0]));
			uint8_t r = hw_reg(i.arg[0].val);
			if (is_xmm(i.arg[0].val)) {
				switch (i.op) {
				case Ostorel: emit_modrm(0x66, 0, 0, 0x0f, 0xd6, r, m, 0, 0); break; /* movq %xmm, m64 */
				case Ostorew: emit_modrm(0x66, 0, 0, 0x0f, 0x7e, r, m, 0, 0); break; /* movd %xmm, m32 */
				default: die("elf: invalid xmm store op %s", optab[i.op].name);
				}
			} else {
				switch (i.op) {
				case Ostorel: emit_modrm(0, 1, 0, 0x89, -1, r, m, 0, 0); break;
				case Ostorew: emit_modrm(0, 0, 0, 0x89, -1, r, m, 0, 0); break;
				case Ostoreh: emit_modrm(0x66, 0, 0, 0x89, -1, r, m, 0, 0); break;
				case Ostoreb: emit_modrm(0, 0, needs_byte_rex(r), 0x88, -1, r, m, 0, 0); break;
				}
			}
		}
		break;
	}

	case Ostores:
	case Ostored: {
		RmOp m = ref_to_rm(i.arg[1], 1, e);
		assert(isreg(i.arg[0]));
		assert(is_xmm(i.arg[0].val));
		uint8_t r = hw_reg(i.arg[0].val);
		uint8_t pfx = (i.op == Ostored) ? 0xf2 : 0xf3;
		emit_modrm(pfx, 0, 0, 0x0f, 0x11, r, m, 0, 0);
		break;
	}

	case Oload: {
		RmOp m = ref_to_rm(i.arg[0], 1, e);
		assert(isreg(i.to));
		uint8_t d = hw_reg(i.to.val);
		if (isfp) {
			assert(is_xmm(i.to.val));
			uint8_t pfx = (i.cls == Kd) ? 0xf2 : 0xf3;
			emit_modrm(pfx, 0, 0, 0x0f, 0x10, d, m, 0, 0);
		} else {
			assert(!is_xmm(i.to.val));
			emit_modrm(0, is64, 0, 0x8b, -1, d, m, 0, 0);
		}
		break;
	}

	case Oloadsw: {
		RmOp m = ref_to_rm(i.arg[0], 1, e);
		assert(isreg(i.to));
		uint8_t d = hw_reg(i.to.val);
		if (i.cls == Kl)
			emit_modrm(0, 1, 0, 0x63, -1, d, m, 0, 0);
		else
			emit_modrm(0, 0, 0, 0x8b, -1, d, m, 0, 0);
		break;
	}

	case Oloaduw: {
		RmOp m = ref_to_rm(i.arg[0], 1, e);
		assert(isreg(i.to));
		emit_modrm(0, 0, 0, 0x8b, -1, hw_reg(i.to.val), m, 0, 0);
		break;
	}

	case Oloadsh: {
		RmOp m = ref_to_rm(i.arg[0], 1, e);
		assert(isreg(i.to));
		emit_modrm(0, is64, 0, 0x0f, 0xbf, hw_reg(i.to.val), m, 0, 0);
		break;
	}

	case Oloaduh: {
		RmOp m = ref_to_rm(i.arg[0], 1, e);
		assert(isreg(i.to));
		emit_modrm(0, is64, 0, 0x0f, 0xb7, hw_reg(i.to.val), m, 0, 0);
		break;
	}

	case Oloadsb: {
		RmOp m = ref_to_rm(i.arg[0], 1, e);
		assert(isreg(i.to));
		emit_modrm(0, is64, 0, 0x0f, 0xbe, hw_reg(i.to.val), m, 0, 0);
		break;
	}

	case Oloadub: {
		RmOp m = ref_to_rm(i.arg[0], 1, e);
		assert(isreg(i.to));
		emit_modrm(0, is64, 0, 0x0f, 0xb6, hw_reg(i.to.val), m, 0, 0);
		break;
	}

	case Oextsw: {
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		assert(isreg(i.to));
		emit_modrm(0, 1, 0, 0x63, -1, hw_reg(i.to.val), s, 0, 0);
		break;
	}

	case Oextuw: {
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		assert(isreg(i.to));
		/* `movl %src, %dst`: a register source takes the store form
		 * (89 /r), as the assembler encodes the text route. */
		if (!s.is_mem)
			emit_modrm(0, 0, 0, 0x89, -1, s.reg, rm_reg(hw_reg(i.to.val)), 0, 0);
		else
			emit_modrm(0, 0, 0, 0x8b, -1, hw_reg(i.to.val), s, 0, 0);
		break;
	}

	case Oextsh: {
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		assert(isreg(i.to));
		emit_modrm(0, is64, 0, 0x0f, 0xbf, hw_reg(i.to.val), s, 0, 0);
		break;
	}

	case Oextuh: {
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		assert(isreg(i.to));
		emit_modrm(0, is64, 0, 0x0f, 0xb7, hw_reg(i.to.val), s, 0, 0);
		break;
	}

	case Oextsb: {
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		assert(isreg(i.to));
		int frex = (!s.is_mem && needs_byte_rex(s.reg));
		emit_modrm(0, is64, frex, 0x0f, 0xbe, hw_reg(i.to.val), s, 0, 0);
		break;
	}

	case Oextub: {
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		assert(isreg(i.to));
		int frex = (!s.is_mem && needs_byte_rex(s.reg));
		emit_modrm(0, is64, frex, 0x0f, 0xb6, hw_reg(i.to.val), s, 0, 0);
		break;
	}

	case Oexts: {
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		assert(isreg(i.to));
		emit_modrm(0xf3, 0, 0, 0x0f, 0x5a, hw_reg(i.to.val), s, 0, 0);
		break;
	}

	case Otruncd: {
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		assert(isreg(i.to));
		emit_modrm(0xf2, 0, 0, 0x0f, 0x5a, hw_reg(i.to.val), s, 0, 0);
		break;
	}

	case Osqrt: {
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		assert(isreg(i.to));
		uint8_t pfx = (i.cls == Kd) ? 0xf2 : 0xf3;
		emit_modrm(pfx, 0, 0, 0x0f, 0x51, hw_reg(i.to.val), s, 0, 0);
		break;
	}

	case Ostosi:
	case Odtosi: {
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		assert(isreg(i.to));
		uint8_t pfx = (i.op == Odtosi) ? 0xf2 : 0xf3;
		emit_modrm(pfx, is64, 0, 0x0f, 0x2c, hw_reg(i.to.val), s, 0, 0);
		break;
	}

	case Oswtof:
	case Osltof: {
		RmOp s = ref_to_rm(i.arg[0], 0, e);
		assert(isreg(i.to));
		uint8_t pfx = (i.cls == Kd) ? 0xf2 : 0xf3;
		int w = (i.op == Osltof) ? 1 : 0;
		if (e->grouped_cvt)
			emit_modrm(0, 0, 0, 0x0f, 0x57, hw_reg(i.to.val), rm_reg(hw_reg(i.to.val)), 0, 0);
		emit_modrm(pfx, w, 0, 0x0f, 0x2a, hw_reg(i.to.val), s, 0, 0);
		break;
	}

	case Ocast:
		if (!isfp) {
			/* float (xmm or slot) -> int (gpr or slot) */
			RmOp d = ref_to_rm(i.to, 0, e);
			if (isreg(i.arg[0])) {
				emit_modrm(0x66, 1, 0, 0x0f, 0x7e, hw_reg(i.arg[0].val), d, 0, 0);
			} else {
				RmOp s = ref_to_rm(i.arg[0], 0, e);
				assert(!d.is_mem);
				emit_modrm(0, 1, 0, 0x8b, -1, d.reg, s, 0, 0);
			}
		} else {
			/* int (gpr or slot) -> float (xmm or slot) */
			RmOp s = ref_to_rm(i.arg[0], 0, e);
			if (isreg(i.to)) {
				emit_modrm(0x66, 1, 0, 0x0f, 0x6e, hw_reg(i.to.val), s, 0, 0);
			} else {
				RmOp d = ref_to_rm(i.to, 0, e);
				assert(!s.is_mem);
				emit_modrm(0, 1, 0, 0x89, -1, s.reg, d, 0, 0);
			}
		}
		break;

	case Ocopy: {
		assert(rtype(i.to) != RMem);
		if (req(i.to, R) || req(i.arg[0], R) || req(i.to, i.arg[0]))
			break;
		int t0 = rtype(i.arg[0]);
		if (i.cls == Kl && t0 == RCon && e->fn->con[i.arg[0].val].type == CBits) {
			int64_t val = e->fn->con[i.arg[0].val].bits.i;
			if (isreg(i.to)) {
				enc_mov_imm_reg(1, hw_reg(i.to.val), val);
				break;
			}
			if (rtype(i.to) == RSlot) {
				RmOp m = ref_to_rm(i.to, 0, e);
				if (fits_i32(val)) {
					emit_modrm(0, 1, 0, 0xc7, -1, 0, m, 4, (uint64_t)val);
				} else {
					emit_modrm(0, 0, 0, 0xc7, -1, 0, m, 4, (uint64_t)(uint32_t)val);
					m.disp += 4;
					emit_modrm(0, 0, 0, 0xc7, -1, 0, m, 4, (uint64_t)(uint32_t)((uint64_t)val >> 32));
				}
				break;
			}
		}
		if (isreg(i.to) && t0 == RCon && e->fn->con[i.arg[0].val].type == CAddr) {
			RmOp m = ref_to_rm(i.arg[0], 1, e);
			emit_modrm(0, is64, 0, 0x8d, -1, hw_reg(i.to.val), m, 0, 0);
			break;
		}
		if (rtype(i.to) == RSlot && (t0 == RSlot || t0 == RMem)) {
			int fk = KWIDE(i.cls) ? Kd : Ks;
			emitcopy(TMP(XMM15), i.arg[0], fk, e);
			emitcopy(i.to, TMP(XMM15), fk, e);
			break;
		}
		if (isfp) {
			if (t0 == RCon) {
				Con *c = &e->fn->con[i.arg[0].val];
				assert(c->type == CBits
					&& (i.cls == Kd ? c->bits.i == 0
					                : (uint32_t)c->bits.i == 0));
				if (isreg(i.to)) {
					assert(is_xmm(i.to.val));
					uint8_t d = hw_reg(i.to.val);
					emit_modrm(0, 0, 0, 0x0f, 0x57, d, rm_reg(d), 0, 0);
				} else {
					RmOp d = ref_to_rm(i.to, 0, e);
					emit_modrm(0, i.cls == Kd ? 1 : 0, 0, 0xc7, -1, 0, d, 4, 0);
				}
				break;
			}
			uint8_t pfx = (i.cls == Kd) ? 0xf2 : 0xf3;
			if (isreg(i.to)) {
				assert(is_xmm(i.to.val));
				if (isreg(i.arg[0]))
					assert(is_xmm(i.arg[0].val));
				RmOp s = ref_to_rm(i.arg[0], 0, e);
				if (!E0.is_coff && isreg(i.arg[0]))
					emit_modrm(0, 0, 0, 0x0f, 0x28, hw_reg(i.to.val), s, 0, 0);
				else
					emit_modrm(pfx, 0, 0, 0x0f, 0x10, hw_reg(i.to.val), s, 0, 0);
			} else {
				RmOp d = ref_to_rm(i.to, 0, e);
				assert(isreg(i.arg[0]));
				assert(is_xmm(i.arg[0].val));
				emit_modrm(pfx, 0, 0, 0x0f, 0x11, hw_reg(i.arg[0].val), d, 0, 0);
			}
		} else {
			if (t0 == RCon) {
				Con *c = &e->fn->con[i.arg[0].val];
				assert(c->type == CBits);
				if (isreg(i.to)) {
					assert(!is_xmm(i.to.val));
					enc_mov_imm_reg(is64, hw_reg(i.to.val), c->bits.i);
				} else {
					RmOp d = ref_to_rm(i.to, 0, e);
					emit_modrm(0, is64, 0, 0xc7, -1, 0, d, 4, (uint64_t)c->bits.i);
				}
			} else if (isreg(i.arg[0])) {
				assert(!is_xmm(i.arg[0].val));
				if (isreg(i.to))
					assert(!is_xmm(i.to.val));
				RmOp d = ref_to_rm(i.to, 0, e);
				emit_modrm(0, is64, 0, 0x89, -1, hw_reg(i.arg[0].val), d, 0, 0);
			} else {
				RmOp s = ref_to_rm(i.arg[0], 0, e);
				assert(isreg(i.to));
				assert(!is_xmm(i.to.val));
				emit_modrm(0, is64, 0, 0x8b, -1, hw_reg(i.to.val), s, 0, 0);
			}
		}
		break;
	}

	case Oaddr:
		assert(isreg(i.to));
		if (rtype(i.arg[0]) == RCon) {
			Con *con = &e->fn->con[i.arg[0].val];
			assert(con->type == CAddr);
			uint8_t d = hw_reg(i.to.val);
			uint32_t sym = sym_ref_qbe(str(con->sym.id));
			if (E0.is_coff) {
				if (con->sym.type != SGlo)
					die("extern/thread unsupported on amd64_win");
				RmOp m = rm_rip_sym(sym, IMAGE_REL_AMD64_REL32, con->bits.i);
				emit_modrm(0, is64, 0, 0x8d, -1, d, m, 0, 0);
				break;
			}
			switch (con->sym.type) {
			case SThr: {
				/* movq %fs:0, %d */
				RmOp fs0;
				memset(&fs0, 0, sizeof fs0);
				fs0.is_mem = 1;
				fs0.base = -1;
				fs0.index = -1;
				fs0.scale = 1;
				fs0.disp = 0;
				fs0.sym = SYM_NONE;
				fs0.seg_fs = 1;
				emit_modrm(0, 1, 0, 0x8b, -1, d, fs0, 0, 0);
				/* leaq sym@tpoff[+off](%d), %d */
				RmOp m = rm_base_disp((int)d, con->bits.i);
				m.sym = sym;
				m.rel_type = R_X86_64_TPOFF32;
				emit_modrm(0, 1, 0, 0x8d, -1, d, m, 0, 0);
				break;
			}
			case SExtThr: {
				assert(!con->bits.i);
				RmOp fs0;
				memset(&fs0, 0, sizeof fs0);
				fs0.is_mem = 1;
				fs0.base = -1;
				fs0.index = -1;
				fs0.scale = 1;
				fs0.disp = 0;
				fs0.sym = SYM_NONE;
				fs0.seg_fs = 1;
				emit_modrm(0, 1, 0, 0x8b, -1, d, fs0, 0, 0);
				/* addq sym@gottpoff(%rip), %d */
				RmOp m = rm_rip_sym(sym, R_X86_64_GOTTPOFF, 0);
				emit_modrm(0, 1, 0, 0x03, -1, d, m, 0, 0);
				break;
			}
			case SExt: {
				assert(!con->bits.i);
				/* movq sym@gotpcrel(%rip), %d */
				RmOp m = rm_rip_sym(sym, R_X86_64_GOTPCREL, 0);
				emit_modrm(0, 1, 0, 0x8b, -1, d, m, 0, 0);
				break;
			}
			default: {
				/* leaq sym[+off](%rip), %d */
				RmOp m = rm_rip_sym(sym, R_X86_64_PC32, con->bits.i);
				emit_modrm(0, is64, 0, 0x8d, -1, d, m, 0, 0);
				break;
			}
			}
		} else {
			RmOp m = ref_to_rm(i.arg[0], 1, e);
			emit_modrm(0, is64, 0, 0x8d, -1, hw_reg(i.to.val), m, 0, 0);
		}
		break;

	case Oswap:
		if (!isreg(i.arg[0]) || !isreg(i.arg[1]))
			die("amd64: invalid Oswap operand");
		if (isfp) {
			emitcopy(TMP(XMM15), i.arg[0], i.cls, e);
			emitcopy(i.arg[0], i.arg[1], i.cls, e);
			emitcopy(i.arg[1], TMP(XMM15), i.cls, e);
		} else {
			RmOp a = ref_to_rm(i.arg[0], 0, e);
			RmOp b = ref_to_rm(i.arg[1], 0, e);
			if (!a.is_mem && !b.is_mem && a.reg != b.reg && (a.reg == 0 || b.reg == 0)) {
				/* Short 90+rd form for xchg %rax/%eax, r (other != 0 avoids 0x90 NOP). */
				uint8_t other = (a.reg == 0) ? b.reg : a.reg;
				if (is64 || other >= 8)
					emit_u8((uint8_t)(0x40u | (is64 ? 0x08u : 0u) | (other >= 8 ? 0x01u : 0u)));
				emit_u8((uint8_t)(0x90u | (other & 7u)));
			} else if (!a.is_mem)
				emit_modrm(0, is64, 0, 0x87, -1, a.reg, b, 0, 0);
			else {
				assert(!b.is_mem);
				emit_modrm(0, is64, 0, 0x87, -1, b.reg, a, 0, 0);
			}
		}
		break;

	case Oxcmp:
		if (isfp) {
			/* ucomiss/ucomisd %S0, %S1 -> reg=arg[1], rm=arg[0] */
			uint8_t pfx = (i.cls == Kd) ? 0x66 : 0x00;
			RmOp s0 = ref_to_rm(i.arg[0], 0, e);
			assert(isreg(i.arg[1]));
			emit_modrm(pfx, 0, 0, 0x0f, 0x2e, hw_reg(i.arg[1].val), s0, 0, 0);
		} else {
			/* cmp%k %0, %1 -> compute %1 - %0; cmp $0, %r == test %r, %r */
			if (rtype(i.arg[0]) == RCon && isreg(i.arg[1])) {
				Con *c = &e->fn->con[i.arg[0].val];
				if (c->type == CBits
				&& (is64 ? c->bits.i : (int64_t)(int32_t)(uint32_t)c->bits.i) == 0) {
					RmOp d = rm_reg(hw_reg(i.arg[1].val));
					e->fus_start = text_pos();
					emit_modrm(0, is64, 0, 0x85, -1, d.reg, d, 0, 0);
					e->fus_end = text_pos();
					break;
				}
			}
			enc_alu_op(is64, 7, i.arg[0], i.arg[1], e);
		}
		break;

	case Oxtest:
		e->fus_start = text_pos();
		if (rtype(i.arg[0]) == RCon) {
			Con *c = &e->fn->con[i.arg[0].val];
			assert(c->type == CBits);
			int64_t v = is64 ? c->bits.i : (int64_t)(int32_t)(uint32_t)c->bits.i;
			assert(fits_i32(v));
			RmOp d = ref_to_rm(i.arg[1], 0, e);
			if (v >= 0 && v <= 0x7f) {
				if (!d.is_mem && d.reg == 0) {
					emit_u8(0xa8);
					emit_u8((uint8_t)v);
				} else {
					int frex = (!d.is_mem && needs_byte_rex(d.reg));
					emit_modrm(0, 0, frex, 0xf6, -1, 0, d, 1, (uint64_t)v);
				}
			} else {
				emit_modrm(0, is64, 0, 0xf7, -1, 0, d, 4, (uint64_t)v);
			}
		} else {
			RmOp a = ref_to_rm(i.arg[0], 0, e);
			RmOp b = ref_to_rm(i.arg[1], 0, e);
			if (!a.is_mem)
				emit_modrm(0, is64, 0, 0x85, -1, a.reg, b, 0, 0);
			else {
				assert(!b.is_mem);
				emit_modrm(0, is64, 0, 0x85, -1, b.reg, a, 0, 0);
			}
		}
		e->fus_end = text_pos();
		break;

	case Ocall:
		switch (rtype(i.arg[0])) {
		case RCon: {
			Con *con = &e->fn->con[i.arg[0].val];
			assert(con->type == CAddr);
			uint32_t sym = (con->sym.type == SPriv)
				? sym_priv_get(amd64_fp_priv_id(str(con->sym.id)), str(con->sym.id))
				: sym_ref_qbe(str(con->sym.id));
			emit_u8(0xe8);
			uint32_t disp_off = text_pos();
			if (E0.is_coff) {
				if (!fits_i32(con->bits.i))
					die("coff: call offset out of range");
				sec_add_reloc(E0.cur_text_sec, disp_off, sym, IMAGE_REL_AMD64_REL32, 0);
				E0.secs[E0.cur_text_sec].relocs[E0.secs[E0.cur_text_sec].nrelocs - 1].is_direct_call = 1;
				emit_u32((uint32_t)(int32_t)con->bits.i);
			} else {
				sec_add_reloc(E0.cur_text_sec, disp_off, sym, R_X86_64_PLT32, con->bits.i - 4);
				emit_u32(0);
			}
			break;
		}
		case RTmp: {
			assert(isreg(i.arg[0]));
			RmOp t = rm_reg(hw_reg(i.arg[0].val));
			emit_modrm(0, 0, 0, 0xff, -1, 2, t, 0, 0);
			break;
		}
		default:
			die("elf: invalid call argument");
		}
		break;

	case Osalloc:
		assert(e->fp == RBP);
		enc_alu_op(1, 5, i.arg[0], TMP(RSP), e);
		if (!req(i.to, R))
			emitcopy(i.to, TMP(RSP), Kl, e);
		break;

	default:
		if (INRANGE(i.op, Oflag, Oflag1)) {
			int c = i.op - Oflag;
			uint8_t cc = cmp_cc[c][0];
			assert(isreg(i.to));
			uint8_t d = hw_reg(i.to.val);
			int frex = needs_byte_rex(d);
			/* setcc %dl */
			emit_modrm(0, 0, frex, 0x0f, (int)(0x90u | cc), 0, rm_reg(d), 0, 0);
			/* movzb%k %dl, %d */
			emit_modrm(0, is64, frex, 0x0f, 0xb6, d, rm_reg(d), 0, 0);
			break;
		}
		if (isxsel(i.op)) {
			int c = i.op - Oxsel;
			assert(isreg(i.to));
			uint8_t d = hw_reg(i.to.val);
			if (req(i.to, i.arg[1])) {
				uint8_t cc = cmp_cc[c][0];
				RmOp s = ref_to_rm(i.arg[0], 0, e);
				emit_modrm(0, is64, 0, 0x0f, (int)(0x40u | cc), d, s, 0, 0);
			} else {
				if (!req(i.to, i.arg[0]))
					emitcopy(i.to, i.arg[0], i.cls, e);
				uint8_t cc = cmp_cc[c][1];
				RmOp s = ref_to_rm(i.arg[1], 0, e);
				emit_modrm(0, is64, 0, 0x0f, (int)(0x40u | cc), d, s, 0, 0);
			}
			break;
		}
		die("elf: unhandled op %s(%c)", optab[i.op].name, "wlsd"[i.cls]);
	}
}

/* ---- Inline PIC Jump Table ---- */

typedef struct {
	uint32_t before, start, end, new_start;
	size_t first, limit;
	int aligned;
	int has_jtbl; /* 0: none, 1: owns inline table, 2: threaded tail referencing jtbl_owner_bid */
	uint32_t jtbl_lea_off;
	uint32_t jtbl_tail_end;
	uint32_t jtbl_njtbl;
	uint32_t jtbl_base_off;
	uint32_t jtbl_new_base;
	uint32_t jtbl_owner_bid;
	size_t jt_first, jt_limit;
} LayoutBlock;

static void
emitjtbl(Blk *b, EF *e, LayoutBlock *l, int emit_table)
{
	uint8_t idx_hw;

	if (rtype(b->jmp.arg) == RSlot) {
		RmOp m = ref_to_rm(b->jmp.arg, 1, e);
		idx_hw = hw_reg(R10);
		/* movl slot(%fp), %r10d (zero-extends to %r10) */
		emit_modrm(0, 0, 0, 0x8b, -1, idx_hw, m, 0, 0);
	} else {
		assert(isreg(b->jmp.arg));
		idx_hw = hw_reg(b->jmp.arg.val);
	}

	if (!qbe_jtbl_bounds_proven(b, e->fn)) {
		/* cmpl $njtbl, %idx_d */
		e->fus_start = text_pos();
		enc_alu_imm(0, 7, rm_reg(idx_hw), (int64_t)(int32_t)b->njtbl);
		e->fus_end = text_pos();

		/* jae default_blk (b->s1) */
		emit_u8(0x0f);
		emit_u8((uint8_t)(0x80u | CC_AE));
		uint32_t jae_disp = text_pos();
		emit_u32(0);
		ef_add_fixup(e, jae_disp, text_pos(), b->s1->id, 1, CC_AE);
	}

	/* leaq tbl(%rip), %r11 */
	uint8_t r11 = hw_reg(R11);
	uint8_t r10 = hw_reg(R10);
	/* 4C 8D 1D <disp32> */
	emit_u8(0x4c);
	emit_u8(0x8d);
	emit_u8((uint8_t)(((r11 & 7u) << 3) | 5u));
	uint32_t lea_disp_off = text_pos();
	emit_u32(0);
	uint32_t lea_next_pc = text_pos();

	/* Ensure %r10 holds zero-extended 32-bit index */
	if (rtype(b->jmp.arg) != RSlot && !amd64_table_word(b)) {
		emit_modrm(0, 0, 0, 0x89, -1, idx_hw, rm_reg(r10), 0, 0);
		idx_hw = r10;
	}

	/* movslq (%r11,%r10,4), %r10 */
	RmOp tbl_elem;
	memset(&tbl_elem, 0, sizeof tbl_elem);
	tbl_elem.is_mem = 1;
	tbl_elem.base = (int)r11;
	tbl_elem.index = (int)idx_hw;
	tbl_elem.scale = 4;
	tbl_elem.sym = SYM_NONE;
	emit_modrm(0, 1, 0, 0x63, -1, r10, tbl_elem, 0, 0);

	/* addq %r10, %r11 */
	emit_modrm(0, 1, 0, 0x01, -1, r10, rm_reg(r11), 0, 0);

	/* jmpq *%r11 */
	emit_modrm(0, 0, 0, 0xff, -1, 4, rm_reg(r11), 0, 0);

	uint32_t tail_end = text_pos();

	l->jtbl_lea_off = lea_disp_off;
	l->jtbl_tail_end = tail_end;
	l->jtbl_njtbl = b->njtbl;
	if (!emit_table) {
		l->has_jtbl = 2;
		l->jtbl_owner_bid = b->jtbl_owner ? b->jtbl_owner->id : b->id;
		return;
	}

	/* Align inline 32-bit offset table to 4 bytes */
	sec_align(E0.cur_text_sec, 4);
	uint32_t tbl_base_off = text_pos();

	/* Patch leaq disp32 */
	patch_u32(text_buf()->data + lea_disp_off,
		(uint32_t)(int32_t)(tbl_base_off - lea_next_pc));

	l->has_jtbl = 1;
	l->jtbl_base_off = tbl_base_off;
	l->jt_first = e->njtfixups;
	for (uint32_t jk = 0; jk < b->njtbl; jk++) {
		uint32_t entry_off = text_pos();
		ef_add_jtfixup(e, entry_off, tbl_base_off, b->jtbl[jk]->id);
		emit_u32(0);
	}
	l->jt_limit = e->njtfixups;
}

/* ---- Function emission ---- */

/* ---- Intrablock arithmetic-FLAGS liveness ----
 *
 * flags_dead_before(i, after): are CF/PF/AF/ZF/SF/OF dead just before i,
 * given whether they are dead just after it?  Sound by construction:
 *  - Ocall: SysV preserves no flags across a call; the call reads none.
 *  - Oxcmp/Oxtest: cmp/test/ucomis[sd] write every arithmetic flag and
 *    read none (emitins also uses `test r,r` for cmp $0, same effect).
 *  - integer Oadd/Osub/Oand/Oor/Oxor: emitins always ends in add/sub/
 *    and/or/xor (Osub may prefix neg); each writes all six flags and reads
 *    none.  When the lea rewrite below replaces an Oadd it writes nothing,
 *    but it only fires when flags are already dead after it, so "dead
 *    before" stays true either way.
 *  - Onop/Odbgloc/Ocopy/Oaddr/Ocast/Oswap/SSE-converts/loads/stores/exts
 *    read no arithmetic flags (Oaddr's SExtThr add may write them), so
 *    dead-after implies dead-before.
 *  - Everything else (setcc, cmov, shifts, ...) is unknown: live.
 * Block exits: only Jjf* conditional jumps read arithmetic flags; Jret0,
 * Jhlt, Jjmp (QBE never carries CPU flags across blocks), and Jjtbl
 * (starts with cmpl) all kill flags. */
static int
flags_dead_before(Ins *i, int after)
{
	switch (i->op) {
	case Ocall: case Oxcmp: case Oxtest:
		return 1;
	case Oadd: case Osub: case Oand: case Oor: case Oxor:
		return !KBASE(i->cls) || after;
	case Onop: case Odbgloc: case Ocopy: case Oaddr:
	case Ocast: case Oswap: case Oswtof: case Osltof:
	case Ostosi: case Odtosi: case Oexts: case Otruncd: case Osqrt:
		return after;
	default:
		return (isload(i->op) || isstore(i->op) || isext(i->op)) ? after : 0;
	}
}

/* `copy 0` into a GPR, flags dead after: xor %r32, %r32 (2-3 bytes, also
 * zero-extends to 64 bits) instead of mov $0, %r32 (5-6 bytes). */
static int
emit_zero_idiom(Ins *i, Fn *fn)
{
	if (i->op != Ocopy || KBASE(i->cls) || req(i->to, R) || !isreg(i->to)
	|| is_xmm(i->to.val) || rtype(i->arg[0]) != RCon)
		return 0;
	Con *c = &fn->con[i->arg[0].val];
	if (c->type != CBits || c->bits.i != 0)
		return 0;
	uint8_t d = hw_reg(i->to.val);
	emit_modrm(0, 0, 0, 0x31, -1, d, rm_reg(d), 0, 0);
	return 1;
}

/* Three-address integer add, flags dead after: lea (a,v), to or
 * lea disp32(a), to instead of mov a, to; add v, to.  Kw uses the 32-bit
 * lea, which truncates the 64-bit sum and zero-extends, so a Kw immediate
 * only needs its low 32 bits (taken sign-extended to fit disp32). */
static int
emit_lea_add(Ins *i, Fn *fn)
{
	if (i->op != Oadd || KBASE(i->cls) || req(i->to, R) || !isreg(i->to)
	|| req(i->to, i->arg[0]) || req(i->to, i->arg[1]))
		return 0;
	Ref a = i->arg[0], v = i->arg[1];
	if (!isreg(a)) {
		Ref t = a;
		a = v;
		v = t;
	}
	if (!isreg(a) || is_xmm(a.val))
		return 0;
	int64_t disp = 0;
	if (isreg(v)) {
		if (is_xmm(v.val) || (req(a, TMP(RSP)) && req(v, TMP(RSP))))
			return 0;
		/* SIB index 100b means "no index": %rsp can only be the base. */
		if (req(v, TMP(RSP))) {
			v = a;
			a = TMP(RSP);
		}
	} else if (rtype(v) == RCon && fn->con[v.val].type == CBits) {
		disp = fn->con[v.val].bits.i;
		if (!KWIDE(i->cls))
			disp = (int64_t)(int32_t)(uint32_t)disp;
		if (!fits_i32(disp))
			return 0;
	} else
		return 0;
	RmOp m = rm_base_disp(hw_reg(a.val), disp);
	if (isreg(v))
		m.index = hw_reg(v.val);
	emit_modrm(0, KWIDE(i->cls), 0, 0x8d, -1, hw_reg(i->to.val), m, 0, 0);
	return 1;
}

static int resolve_custom_sec(const char *sec_str, const char *secf_str);
static int coff_add_sec(const char *name, uint32_t coff_flags, uint64_t align, int is_nobits);
static int coff_shared_sec(int *slot, const char *name, uint32_t flags, uint64_t align, int is_nobits);
static int coff_resolve_custom_sec(const char *sec_str, const char *secf_str, int is_code);

/* ---- Win64 (amd64_win) frame, prologue, epilogue & x64 SEH ---- */

static int
winabi_uses_xmm15(Fn *fn)
{
	for (Blk *b = fn->start; b; b = b->link) {
		for (Ins *i = b->ins; i < &b->ins[b->nins]; i++) {
			if (i->op == Odiv && req(i->to, i->arg[1]))
				return 1;
			if (i->op == Oswap && KBASE(i->cls))
				return 1;
			if (req(i->to, R) || req(i->arg[0], R) || req(i->to, i->arg[0]))
				continue;
			int t0 = rtype(i->arg[0]);
			if (rtype(i->to) == RSlot && (t0 == RSlot || t0 == RMem))
				return 1;
		}
	}
	return 0;
}

static void
winabi_framesz(EF *e)
{
	e->xmm_save = e->fn->reg & (BIT(XMM15) - BIT(XMM6));
	if (winabi_uses_xmm15(e->fn))
		e->xmm_save |= BIT(XMM15);
	e->nxmm = 0;
	for (int *r = amd64_winabi_xclob; *r >= 0; r++)
		if (e->xmm_save & BIT(*r))
			e->nxmm++;
	e->nclob = 0;
	for (int *r = amd64_winabi_rclob; *r >= 0; r++)
		if (e->fn->reg & BIT(*r))
			e->nclob++;
	uint64_t f = ((uint64_t)e->fn->slot + 3ULL) & ~3ULL;
	e->locsz = 4ULL * f;
	e->framed = (e->fp == RBP) || f || e->nclob || e->nxmm;
	uint64_t o = 0;
	uint64_t npush = (uint64_t)e->nclob + (uint64_t)(e->fp == RBP);
	if (e->framed)
		o = (npush + 1ULL) & 1ULL;
	e->fsz = e->locsz + 16ULL * (uint64_t)e->nxmm + 8ULL * o;
	if (e->fsz > (uint64_t)INT32_MAX)
		die("coff: stack frame too large");
}

static int64_t
winabi_xmmoff(EF *e, int k)
{
	return (int64_t)(e->locsz + 16ULL * (uint64_t)k);
}

static void
winabi_add_uop(EF *e, uint8_t kind, uint8_t reg, uint64_t val)
{
	if (!win_seh)
		return;
	uint64_t off = (uint64_t)text_pos() - e->fn_start;
	if (off > 255ULL)
		die("coff: x64 SEH prologue exceeds 255 bytes in %s", e->fn->name);
	if (e->nuops >= 32)
		die("coff: too many x64 SEH unwind ops in %s", e->fn->name);
	WinUnwindOp *u = &e->uops[e->nuops++];
	u->off = (uint8_t)off;
	u->kind = kind;
	u->reg = reg;
	u->val = val;
}

static void
winabi_xmmsave(EF *e, int restore)
{
	int k = 0;
	for (int *r = amd64_winabi_xclob; *r >= 0; r++) {
		if (!(e->xmm_save & BIT(*r)))
			continue;
		int64_t off = winabi_xmmoff(e, k);
		uint8_t x = hw_reg(*r);
		if (restore) {
			/* movups off(%fp), %xmmN */
			emit_modrm(0, 0, 0, 0x0f, 0x10, x, rm_base_disp((int)hw_reg(e->fp), off), 0, 0);
		} else {
			/* movups %xmmN, off(%rsp) */
			emit_modrm(0, 0, 0, 0x0f, 0x11, x, rm_base_disp((int)hw_reg(RSP), off), 0, 0);
			winabi_add_uop(e, UWOP_SAVE_XMM128, x, (uint64_t)off);
		}
		k++;
	}
}

static void
winabi_prologue(Fn *fn, EF *e)
{
	if (fn->vararg) {
		/* movq %rcx/%rdx/%r8/%r9, 8/16/24/32(%rsp) */
		emit_modrm(0, 1, 0, 0x89, -1, hw_reg(RCX), rm_base_disp((int)hw_reg(RSP), 8), 0, 0);
		emit_modrm(0, 1, 0, 0x89, -1, hw_reg(RDX), rm_base_disp((int)hw_reg(RSP), 16), 0, 0);
		emit_modrm(0, 1, 0, 0x89, -1, hw_reg(R8),  rm_base_disp((int)hw_reg(RSP), 24), 0, 0);
		emit_modrm(0, 1, 0, 0x89, -1, hw_reg(R9),  rm_base_disp((int)hw_reg(RSP), 32), 0, 0);
	}
	if (!e->framed)
		return;
	if (e->fp == RBP) {
		enc_push_reg(hw_reg(RBP));
		winabi_add_uop(e, UWOP_PUSH_NONVOL, hw_reg(RBP), 0);
	}
	for (int *r = amd64_winabi_rclob; *r >= 0; r++) {
		if (fn->reg & BIT(*r)) {
			enc_push_reg(hw_reg(*r));
			winabi_add_uop(e, UWOP_PUSH_NONVOL, hw_reg(*r), 0);
		}
	}
	if (e->fsz >= 4096) {
		/* leaq -fsz(%rsp), %r10 */
		emit_modrm(0, 1, 0, 0x8d, -1, hw_reg(R10),
			rm_base_disp((int)hw_reg(RSP), -(int64_t)e->fsz), 0, 0);
		/* movq %rsp, %r11 */
		emit_modrm(0, 1, 0, 0x89, -1, hw_reg(RSP), rm_reg(hw_reg(R11)), 0, 0);
		uint32_t loop_top = text_pos();
		/* subq $4096, %r11 */
		enc_alu_imm(1, 5, rm_reg(hw_reg(R11)), 4096);
		/* cmpq %r10, %r11 */
		emit_modrm(0, 1, 0, 0x39, -1, hw_reg(R10), rm_reg(hw_reg(R11)), 0, 0);
		/* jbe done */
		emit_u8((uint8_t)(0x70u | CC_BE));
		uint32_t jbe_disp = text_pos();
		emit_u8(0);
		uint32_t jbe_next = text_pos();
		/* orq $0, (%r11) */
		enc_alu_imm(1, 1, rm_base_disp((int)hw_reg(R11), 0), 0);
		/* jmp loop_top */
		emit_u8(0xeb);
		int64_t back = (int64_t)loop_top - (int64_t)(text_pos() + 1u);
		assert(fits_i8(back));
		emit_u8((uint8_t)(int8_t)back);
		int64_t fwd = (int64_t)text_pos() - (int64_t)jbe_next;
		assert(fits_i8(fwd));
		text_buf()->data[jbe_disp] = (uint8_t)(int8_t)fwd;
	}
	if (e->fsz) {
		/* subq $fsz, %rsp */
		enc_alu_imm(1, 5, rm_reg(hw_reg(RSP)), (int64_t)e->fsz);
		winabi_add_uop(e, UWOP_ALLOC_LARGE, 0, e->fsz);
		if (e->fsz >= 4000) {
			/* orq $0, (%rsp) */
			enc_alu_imm(1, 1, rm_base_disp((int)hw_reg(RSP), 0), 0);
		}
	}
	if (e->fp == RBP) {
		/* movq %rsp, %rbp */
		emit_modrm(0, 1, 0, 0x89, -1, hw_reg(RSP), rm_reg(hw_reg(RBP)), 0, 0);
		winabi_add_uop(e, UWOP_SET_FPREG, hw_reg(RBP), 0);
	}
	winabi_xmmsave(e, 0);
	uint64_t pend = (uint64_t)text_pos() - e->fn_start;
	if (win_seh && pend > 255ULL)
		die("coff: x64 SEH prologue exceeds 255 bytes in %s", fn->name);
	e->prolog_end = (uint32_t)pend;
}

static void
winabi_epilogue(Fn *fn, EF *e)
{
	winabi_xmmsave(e, 1);
	if (e->fp == RBP) {
		/* leaq fsz(%rbp), %rsp */
		emit_modrm(0, 1, 0, 0x8d, -1, hw_reg(RSP),
			rm_base_disp((int)hw_reg(RBP), (int64_t)e->fsz), 0, 0);
	} else if (e->fsz) {
		/* addq $fsz, %rsp */
		enc_alu_imm(1, 0, rm_reg(hw_reg(RSP)), (int64_t)e->fsz);
	}
	for (int *r = &amd64_winabi_rclob[NCLR_WIN]; r > amd64_winabi_rclob; ) {
		if (fn->reg & BIT(*--r))
			enc_pop_reg(hw_reg(*r));
	}
	if (e->fp == RBP)
		enc_pop_reg(hw_reg(RBP));
	emit_u8(0xc3); /* ret */
}

static void
coff_emit_fn_seh(EF *e, int text_sec, uint64_t fn_start, uint64_t fn_size)
{
	uint16_t codes[128];
	uint32_t ncodes = 0;

	/* Emit UNWIND_CODE slots in descending CodeOffset order */
	for (int idx = e->nuops - 1; idx >= 0; idx--) {
		WinUnwindOp *u = &e->uops[idx];
		switch (u->kind) {
		case UWOP_PUSH_NONVOL:
			codes[ncodes++] = (uint16_t)((uint32_t)u->off | ((((uint32_t)u->reg << 4) | UWOP_PUSH_NONVOL) << 8));
			break;
		case UWOP_ALLOC_LARGE: {
			uint64_t sz = u->val;
			assert(sz >= 8 && (sz & 7ULL) == 0);
			if (sz <= 128ULL) {
				uint32_t info = (uint32_t)(sz / 8ULL - 1ULL);
				codes[ncodes++] = (uint16_t)((uint32_t)u->off | (((info << 4) | UWOP_ALLOC_SMALL) << 8));
			} else if (sz <= 524280ULL) {
				codes[ncodes++] = (uint16_t)((uint32_t)u->off | (UWOP_ALLOC_LARGE << 8));
				codes[ncodes++] = (uint16_t)(sz / 8ULL);
			} else {
				codes[ncodes++] = (uint16_t)((uint32_t)u->off | (((1u << 4) | UWOP_ALLOC_LARGE) << 8));
				codes[ncodes++] = (uint16_t)(sz & 0xffffULL);
				codes[ncodes++] = (uint16_t)((sz >> 16) & 0xffffULL);
			}
			break;
		}
		case UWOP_SET_FPREG:
			codes[ncodes++] = (uint16_t)((uint32_t)u->off | (UWOP_SET_FPREG << 8));
			break;
		case UWOP_SAVE_XMM128: {
			uint64_t off = u->val;
			assert((off & 15ULL) == 0);
			if (off <= 0x7fff0ULL) {
				codes[ncodes++] = (uint16_t)((uint32_t)u->off | ((((uint32_t)u->reg << 4) | UWOP_SAVE_XMM128) << 8));
				codes[ncodes++] = (uint16_t)(off / 16ULL);
			} else {
				codes[ncodes++] = (uint16_t)((uint32_t)u->off | ((((uint32_t)u->reg << 4) | UWOP_SAVE_XMM128_FAR) << 8));
				codes[ncodes++] = (uint16_t)(off & 0xffffULL);
				codes[ncodes++] = (uint16_t)((off >> 16) & 0xffffULL);
			}
			break;
		}
		default:
			die("coff: unexpected SEH unwind op %u", u->kind);
		}
	}
	assert(ncodes <= 128u);

	uint32_t ro_fl = IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ;
	uint8_t tsel = E0.secs[text_sec].coff_comdat_sel;
	int is_comdat = (tsel == IMAGE_COMDAT_SELECT_NODUPLICATES || tsel == IMAGE_COMDAT_SELECT_ANY);
	int xdata_sec, pdata_sec;
	if (is_comdat) {
		xdata_sec = coff_add_sec(".xdata", ro_fl | IMAGE_SCN_LNK_COMDAT, 4, 0);
		E0.secs[xdata_sec].coff_comdat_sel = IMAGE_COMDAT_SELECT_ASSOCIATIVE;
		E0.secs[xdata_sec].coff_assoc_sec = text_sec;
		pdata_sec = coff_add_sec(".pdata", ro_fl | IMAGE_SCN_LNK_COMDAT, 4, 0);
		E0.secs[pdata_sec].coff_comdat_sel = IMAGE_COMDAT_SELECT_ASSOCIATIVE;
		E0.secs[pdata_sec].coff_assoc_sec = text_sec;
	} else {
		xdata_sec = coff_shared_sec(&E0.coff_xdata_sec, ".xdata", ro_fl, 4, 0);
		pdata_sec = coff_shared_sec(&E0.coff_pdata_sec, ".pdata", ro_fl, 4, 0);
	}

	sec_align(xdata_sec, 4);
	uint64_t xdata_off = sec_size(&E0.secs[xdata_sec]);
	Buf *xb = &E0.secs[xdata_sec].buf;
	buf_put_u8(xb, 0x01u); /* Version=1, Flags=0 */
	buf_put_u8(xb, (uint8_t)e->prolog_end);
	buf_put_u8(xb, (uint8_t)ncodes);
	buf_put_u8(xb, (e->fp == RBP) ? 0x05u : 0x00u); /* FrameReg=RBP(5), FrameOff=0 */
	for (uint32_t k = 0; k < ncodes; k++)
		buf_put_u16(xb, codes[k]);
	if (ncodes & 1u)
		buf_put_u16(xb, 0u);

	sec_align(pdata_sec, 4);
	uint64_t pdata_off = sec_size(&E0.secs[pdata_sec]);
	Buf *pb = &E0.secs[pdata_sec].buf;
	sec_add_sec_reloc(pdata_sec, pdata_off + 0, text_sec, IMAGE_REL_AMD64_ADDR32NB);
	buf_put_u32(pb, (uint32_t)fn_start);
	sec_add_sec_reloc(pdata_sec, pdata_off + 4, text_sec, IMAGE_REL_AMD64_ADDR32NB);
	buf_put_u32(pb, (uint32_t)(fn_start + fn_size));
	sec_add_sec_reloc(pdata_sec, pdata_off + 8, xdata_sec, IMAGE_REL_AMD64_ADDR32NB);
	buf_put_u32(pb, (uint32_t)xdata_off);
}

/* Unified branch relaxation for exclusive function sections (with or without
 * 16-byte loop alignment and/or inline jump tables).  Start all branches short
 * and monotonically widen until fixed point; recompute 16-byte block alignment
 * and 4-byte jump-table alignment at every iteration. */
static void
relaxloops(Fn *fn, EF *e, LayoutBlock *blocks)
{
	Sec *sec = &E0.secs[E0.cur_text_sec];
	size_t nf = e->nfixups, r = 0;
	uint8_t *wide = calloc(nf, 1);
	uint32_t *next = emalloc(nf * sizeof *next);
	Buf out = {0};
	if (!wide)
		die("elf: out of memory");
	int changed;
	uint32_t pc;
	size_t rounds = 0;
	do {
		if (++rounds > nf + 1)
			die("elf: branch relaxation failed to converge");
		changed = 0;
		pc = blocks[fn->start->id].before;
		for (Blk *b = fn->start; b; b = b->link) {
			LayoutBlock *l = blocks + b->id;
			if (l->aligned == 2) {
				pc = (uint32_t)align_up(pc, 16);
			} else if (l->aligned == 1) {
				uint32_t pad = (16u - (pc & 15u)) & 15u;
				if (pad <= 7u)
					pc += pad;
			}
			l->new_start = pc;
			/* Only the first branch can be conditional. Recompute its
			 * padding in layout order for each monotone widening round.
			 * Comparing the exclusive end also catches ending on 32B. */
			uint32_t pad = 0, shrink = 0;
			for (size_t k = l->first; k < l->limit; k++) {
				BrFixup *f = e->fixups + k;
				if (!wide[k])
					shrink += f->is_cond ? 4u : 3u;
				uint32_t end = pc + (f->next_pc - l->start) - shrink;
				if (f->guard_len) {
					assert(k == l->first && f->guard_len < 32);
					uint32_t start = end + shrink - f->guard_len;
					pad = (start >> 5) == (end >> 5) ? 0 : 32 - (start & 31);
					f->pad = (uint8_t)pad;
				}
				next[k] = end + pad;
			}
			pc += (l->has_jtbl ? l->jtbl_tail_end : l->end) - l->start + pad - shrink;
			if (l->has_jtbl == 1) {
				l->jtbl_new_base = (uint32_t)align_up(pc, 4);
				pc = l->jtbl_new_base + l->jtbl_njtbl * 4u;
			}
		}
		for (size_t k = 0; k < nf; k++) {
			int64_t d = (int64_t)blocks[e->fixups[k].target_bid].new_start - (int64_t)next[k];
			if (!wide[k] && !fits_i8(d)) {
				wide[k] = 1;
				changed = 1;
			}
		}
	} while (changed);
	assert(blocks[fn->start->id].new_start == blocks[fn->start->id].start);
	buf_put(&out, sec->buf.data, blocks[fn->start->id].before);
	while (r < sec->nrelocs && sec->relocs[r].offset < out.len)
		r++;
	for (Blk *b = fn->start; b; b = b->link) {
		LayoutBlock *l = blocks + b->id;
		emit_nops(&out, l->new_start - out.len);
		uint32_t stop = (l->has_jtbl && l->first == l->limit) ? l->jtbl_tail_end : l->end;
		uint32_t split = stop, pad = 0;
		if (l->first != l->limit) {
			BrFixup *f = e->fixups + l->first;
			stop = f->disp_off - (f->is_cond ? 2u : 1u);
			pad = f->pad;
			split = pad ? f->next_pc - f->guard_len : stop;
			assert(l->start <= split && split <= stop);
		}
		while (r < sec->nrelocs && sec->relocs[r].offset < stop) {
			assert(sec->relocs[r].offset >= l->start);
			uint64_t off = sec->relocs[r].offset;
			sec->relocs[r].offset = l->new_start + (off - l->start) + (off >= split ? pad : 0);
			r++;
		}
		buf_put(&out, sec->buf.data + l->start, split - l->start);
		if (pad) {
			emit_nops(&out, pad);
			buf_put(&out, sec->buf.data + split, stop - split);
		}
		for (size_t k = l->first; k < l->limit; k++) {
			BrFixup *f = e->fixups + k;
			int64_t d = (int64_t)blocks[f->target_bid].new_start - (int64_t)next[k];
			assert(stop == f->disp_off - (f->is_cond ? 2u : 1u));
			stop = f->next_pc;
			if (wide[k]) {
				if (!fits_i32(d))
					die("elf: branch out of 2GB range in %s", fn->name);
				if (f->is_cond)
					buf_put_u8(&out, 0x0f);
				buf_put_u8(&out, f->is_cond ? (uint8_t)(0x80u | f->cc) : 0xe9);
				buf_put_u32(&out, (uint32_t)(int32_t)d);
			} else {
				assert(fits_i8(d));
				buf_put_u8(&out, f->is_cond ? (uint8_t)(0x70u | f->cc) : 0xeb);
				buf_put_u8(&out, (uint8_t)(int8_t)d);
			}
			assert(out.len == next[k]);
		}
		if (l->has_jtbl) {
			uint32_t lea_disp_new;
			if (l->first != l->limit) {
				BrFixup *f = e->fixups + l->first;
				uint32_t tail_start = (uint32_t)out.len;
				uint32_t tail_len = l->jtbl_tail_end - f->next_pc;
				buf_put(&out, sec->buf.data + f->next_pc, tail_len);
				lea_disp_new = tail_start + (l->jtbl_lea_off - f->next_pc);
			} else {
				lea_disp_new = l->new_start + (l->jtbl_lea_off - l->start);
			}
			uint32_t tbl_base;
			if (l->has_jtbl == 1) {
				tbl_base = l->jtbl_new_base;
			} else {
				assert(blocks[l->jtbl_owner_bid].has_jtbl == 1);
				tbl_base = blocks[l->jtbl_owner_bid].jtbl_new_base;
			}
			int64_t lea_d = (int64_t)tbl_base - (int64_t)(lea_disp_new + 4u);
			if (!fits_i32(lea_d))
				die("elf: jtbl lea out of range in %s", fn->name);
			patch_u32(out.data + lea_disp_new, (uint32_t)(int32_t)lea_d);
			if (l->has_jtbl == 1) {
				while (out.len < l->jtbl_new_base)
					buf_put_u8(&out, 0x00);
				for (size_t jk = l->jt_first; jk < l->jt_limit; jk++) {
					int64_t d = (int64_t)blocks[e->jtfixups[jk].target_bid].new_start
						- (int64_t)l->jtbl_new_base;
					if (!fits_i32(d))
						die("elf: jtbl offset out of range in %s", fn->name);
					buf_put_u32(&out, (uint32_t)(int32_t)d);
				}
			}
		} else {
			assert(stop == l->end);
		}
	}
	assert(r == sec->nrelocs && out.len == pc);
	free(sec->buf.data);
	sec->buf = out;
	free(wide);
	free(next);
}

/* Restore the callee-saved registers and pop the frame (no ret). */
static void
sysv_epilogue(Fn *fn, EF *e)
{
	if (fn->dynalloc) {
		/* movq %rbp, %rsp */
		emit_modrm(0, 1, 0, 0x89, -1, hw_reg(RBP), rm_reg(hw_reg(RSP)), 0, 0);
		uint64_t tot = e->fsz + (uint64_t)e->nclob * 8;
		if (tot) {
			if (tot <= (uint64_t)INT32_MAX) {
				enc_alu_imm(1, 5, rm_reg(hw_reg(RSP)), (int64_t)tot);
			} else {
				enc_mov_imm_reg(1, hw_reg(R11), (int64_t)tot);
				emit_modrm(0, 1, 0, 0x29, -1, hw_reg(R11), rm_reg(hw_reg(RSP)), 0, 0);
			}
		}
	}
	for (int *r = &amd64_sysv_rclob[NCLR_SYSV]; r > amd64_sysv_rclob; ) {
		if (fn->reg & BIT(*--r))
			enc_pop_reg(hw_reg(*r));
	}
	if (e->fp == RBP) {
		emit_u8(0xc9); /* leave */
	} else if (e->fsz) {
		if (e->fsz <= (uint64_t)INT32_MAX) {
			enc_alu_imm(1, 0, rm_reg(hw_reg(RSP)), (int64_t)e->fsz);
		} else {
			enc_mov_imm_reg(1, hw_reg(R11), (int64_t)e->fsz);
			emit_modrm(0, 1, 0, 0x01, -1, hw_reg(R11), rm_reg(hw_reg(RSP)), 0, 0);
		}
	}
}

void
amd64_elf_fn(Fn *fn)
{
	EF e;
	TailPlan tp = {0};
	TailCost tc;
	memset(&e, 0, sizeof e);
	e.fn = fn;

	uint64_t al;
	if (E0.is_coff) {
		al = fn->lnk.align > 0 ? (uint64_t)fn->lnk.align : 16ULL;
		if (al < 16)
			al = 16;
	} else {
		/* parse.c sets default fn->lnk.align = 16; keep ELF function
		 * sections byte-aligned by default and promote on demand
		 * (4 for inline jump tables, 32 for exclusive sections with loops). */
		al = fn->lnk.align > 16 ? (uint64_t)fn->lnk.align : 1ULL;
	}
	int fn_sec = SEC_TEXT;
	int is_coff_comdat = 0;
	if (E0.is_coff) {
		if (fn->lnk.sec) {
			fn_sec = coff_resolve_custom_sec(fn->lnk.sec, fn->lnk.secf, 1);
		} else {
			uint32_t tfl = IMAGE_SCN_CNT_CODE | IMAGE_SCN_MEM_EXECUTE | IMAGE_SCN_MEM_READ;
			is_coff_comdat = (fn->lnk.priv == 0 && fn->name[0] != '"' && fn->name[0] != '\0');
			fn_sec = coff_add_sec(".text", tfl | (is_coff_comdat ? IMAGE_SCN_LNK_COMDAT : 0u), al, 0);
			if (is_coff_comdat)
				E0.secs[fn_sec].coff_comdat_sel = fn->lnk.weak
					? IMAGE_COMDAT_SELECT_ANY : IMAGE_COMDAT_SELECT_NODUPLICATES;
		}
	} else if (fn->lnk.sec) {
		fn_sec = resolve_custom_sec(fn->lnk.sec, fn->lnk.secf);
	} else if (fn->name[0] != '\0') {
		char sname[224];
		make_subsec_name(sname, sizeof sname,
			pion_is_startup_sym(fn->name) ? ".text.startup." : ".text.", fn->name);
		fn_sec = add_sec(sname, SHT_PROGBITS, SHF_ALLOC | SHF_EXECINSTR, al, 0);
	}
	E0.cur_text_sec = fn_sec;
	sec_align(E0.cur_text_sec, al);

	uint64_t fn_start = sec_size(&E0.secs[E0.cur_text_sec]);
	e.fn_start = fn_start;
	int exclusive_sec = (fn->lnk.sec == NULL
		&& (E0.is_coff || E0.cur_text_sec != SEC_TEXT)
		&& fn_start == 0 && E0.secs[E0.cur_text_sec].nrelocs == 0);
	LayoutBlock *layout = emalloc((fn->nblk ? fn->nblk : 1) * sizeof *layout);
	uint32_t fn_sym;
	if (fn->lnk.priv > 0) {
		fn_sym = sym_priv_get(fn->lnk.priv - 1, fn->name);
		SymEnt *pe = &E0.syms[fn_sym];
		pe->defined = 1;
		pe->is_common = 0;
		pe->is_export = 0;
		pe->sec_idx = E0.cur_text_sec;
		pe->offset = fn_start;
		pe->st_type = STT_FUNC;
		if (E0.cur_text_sec >= 0)
			E0.secs[E0.cur_text_sec].has_sym = 1;
	} else {
		fn_sym = sym_define(fn->name, E0.cur_text_sec, fn_start, fn->lnk.export, STT_FUNC);
		if (fn->lnk.weak)
			E0.syms[fn_sym].is_weak = 1;
	}
	if (is_coff_comdat)
		E0.secs[E0.cur_text_sec].coff_comdat_sym = (int)fn_sym;

	if (E0.is_coff) {
		e.fp = (fn->vararg || fn->dynalloc) ? RBP : RSP;
		winabi_framesz(&e);
		winabi_prologue(fn, &e);
	} else {
		amd64_sysv_tailcost(fn, &tc);
		qbe_tailplan(fn, &tp, &tc);
		if (amd64_sysv_rbp(fn, &tp)) {
			e.fp = RBP;
			enc_push_reg(hw_reg(RBP));
			/* movq %rsp, %rbp */
			emit_modrm(0, 1, 0, 0x89, -1, hw_reg(RSP), rm_reg(hw_reg(RBP)), 0, 0);
		} else {
			e.fp = RSP;
		}

		sysv_framesz(&e);
		if (e.fsz) {
			if (e.fsz <= (uint64_t)INT32_MAX) {
				enc_alu_imm(1, 5, rm_reg(hw_reg(RSP)), (int64_t)e.fsz);
			} else {
				enc_mov_imm_reg(1, hw_reg(R11), (int64_t)e.fsz);
				emit_modrm(0, 1, 0, 0x29, -1, hw_reg(R11), rm_reg(hw_reg(RSP)), 0, 0);
			}
		}

		if (fn->vararg) {
			int o = -176;
			for (int *r = amd64_sysv_rsave; r < &amd64_sysv_rsave[6]; r++, o += 8) {
				emit_modrm(0, 1, 0, 0x89, -1, hw_reg(*r), rm_base_disp(hw_reg(RBP), o), 0, 0);
			}
			for (int n = 0; n < 8; n++, o += 16) {
				/* movaps %xmmN, o(%rbp) */
				emit_modrm(0, 0, 0, 0x0f, 0x29, (uint8_t)n, rm_base_disp(hw_reg(RBP), o), 0, 0);
			}
		}

		for (int *r = amd64_sysv_rclob; r < &amd64_sysv_rclob[NCLR_SYSV]; r++) {
			if (fn->reg & BIT(*r)) {
				enc_push_reg(hw_reg(*r));
				e.nclob++;
			}
		}
	}

	uint32_t *blk_off = emalloc((fn->nblk ? fn->nblk : 1) * sizeof *blk_off);
	int lbl = 0;
	Ins *carry = 0;

	for (Blk *b = fn->start; b; b = b->link) {
		LayoutBlock *l = layout + b->id;
		Ins *tail = tp.tc ? tp.tc[b->id] : 0;
		/* a move carried in from the block falling into this one
		 * (amd64_moveback; the same decisions as emit.c) */
		Ins *mov64 = b->npred > 1 ? 0 : carry, *rccall = 0;
		char rcstub[24], tailstub[24];
		tailstub[0] = 0;
		carry = 0;
		memset(l, 0, sizeof *l);
		l->before = text_pos();
		l->first = e.nfixups;
		if (tp.dead && tp.dead[b->id]) {
			/* empty return block only tail calls led to */
			l->start = l->end = blk_off[b->id] = text_pos();
			l->limit = e.nfixups;
			lbl = 1;
			continue;
		}
		if (!E0.is_coff && b->loop > 1 && (lbl || b->npred > 1)) {
			uint p;
			for (p = 0; p < b->npred; p++)
				if (b->pred[p]->id >= b->id)
					break;
			if (p != b->npred) {
				Sec *ts = &E0.secs[E0.cur_text_sec];
				uint64_t cur = sec_size(ts);
				uint64_t pad = (16ULL - (cur & 15ULL)) & 15ULL;
				uint64_t align = exclusive_sec ? 32 : 16;
				if (ts->align < align)
					ts->align = align;
				if (b->loop >= 100) {
					l->aligned = 2;
					if (pad > 0)
						emit_nops(&ts->buf, (size_t)pad);
				} else {
					l->aligned = 1;
					if (pad > 0 && pad <= 7ULL)
						emit_nops(&ts->buf, (size_t)pad);
				}
			}
		}
		l->start = blk_off[b->id] = text_pos();

		e.grouped_cvt = E0.is_coff ? 0 : amd64_grouped_cvt(b);
		/* dead[n]: arithmetic flags dead just before b->ins[n]. */
		uint8_t *dead = emalloc(b->nins + 1);
		dead[b->nins] = b->jmp.type == Jret0 || b->jmp.type == Jhlt
			|| b->jmp.type == Jjmp || b->jmp.type == Jjtbl;
		for (uint n = b->nins; n > 0; n--)
			dead[n-1] = flags_dead_before(&b->ins[n-1], dead[n]);
		uint32_t w32 = 0;
		for (uint n = 0; n < b->nins; n++) {
			Ins *i = &b->ins[n];
			if (i == tail)
				continue;
			if (i == rccall) {
				/* the call whose argument move went: its register's stub */
				emit_u8(0xe8);
				sec_add_reloc(E0.cur_text_sec, text_pos(), sym_ref_qbe(rcstub),
					E0.is_coff ? IMAGE_REL_AMD64_REL32 : R_X86_64_PLT32,
					E0.is_coff ? 0 : -4);
				if (E0.is_coff)
					E0.secs[E0.cur_text_sec].relocs[E0.secs[E0.cur_text_sec].nrelocs - 1].is_direct_call = 1;
				emit_u32(0);
				w32 = amd64_w32_update(i, w32);
				rccall = 0;
				continue;
			}
			if (amd64_moveback(b->ins, i, mov64)) {
				w32 = amd64_w32_update(i, w32);
				continue;
			}
			{
				Ins *rc = amd64_rcstub(fn, i, &b->ins[b->nins], tail, rcstub);
				if (rc) {
					if (rc == tail)
						strcpy(tailstub, rcstub);
					else
						rccall = rc;
					w32 = amd64_w32_update(i, w32);
					continue;
				}
			}
			if (i->op == Oextuw && i->cls == Kl && isreg(i->to)
			&& req(i->to, i->arg[0]) && (w32 & amd64_gpr_bit(i->to.val)))
				continue;
			if (dead[n+1] && (emit_zero_idiom(i, fn) || emit_lea_add(i, fn))) {
				w32 = amd64_w32_update(i, w32);
				continue;
			}
			emitins(*i, &e);
			w32 = amd64_w32_update(i, w32);
			if (i->op != Onop && i->op != Odbgloc)
				mov64 = amd64_gpcopy(i) ? i : 0;
		}
		free(dead);

		lbl = 1;
		if (tail) {
			/* direct tail call: pop the frame, then jmp rel32 */
			Con *con = &fn->con[tail->arg[0].val];
			uint32_t sym = tailstub[0] ? sym_ref_qbe(tailstub)
				: (con->sym.type == SPriv)
				? sym_priv_get(amd64_fp_priv_id(str(con->sym.id)), str(con->sym.id))
				: sym_ref_qbe(str(con->sym.id));
			sysv_epilogue(fn, &e);
			emit_u8(0xe9);
			sec_add_reloc(E0.cur_text_sec, text_pos(), sym, R_X86_64_PLT32, -4);
			emit_u32(0);
			l->limit = e.nfixups;
			l->end = text_pos();
			continue;
		}
		switch (b->jmp.type) {
		case Jhlt:
			emit_u8(0x0f);
			emit_u8(0x0b);
			break;

		case Jret0:
			if (E0.is_coff) {
				winabi_epilogue(fn, &e);
				break;
			}
			sysv_epilogue(fn, &e);
			emit_u8(0xc3); /* ret */
			break;

		case Jjmp: {
			Blk *ht = qbe_threaded_jtbl_target(b, fn);
			if (ht) {
				for (uint hn = 0; hn < ht->nins; hn++) {
					if (ht->ins[hn].op == Onop || ht->ins[hn].op == Odbgloc)
						continue;
					emitins(ht->ins[hn], &e);
				}
				emitjtbl(ht, &e, l, 0);
				break;
			}
		}
		Jmp:
			if (b->s1 != b->link) {
				emit_u8(0xe9);
				uint32_t disp_off = text_pos();
				emit_u32(0);
				ef_add_fixup(&e, disp_off, text_pos(), b->s1->id, 0, 0);
			} else {
				lbl = 0;
				if (b->jmp.type == Jjmp)
					carry = amd64_lastcopy(b->ins, &b->ins[b->nins], mov64);
			}
			break;

		case Jjtbl:
			emitjtbl(b, &e, l, !b->jtbl_owner);
			break;

		default: {
			int c = b->jmp.type - Jjf;
			if (0 <= c && c < NCmp) {
				int n;
				if (b->link == b->s2 || (E0.is_coff && c >= NCmpI)) {
					Blk *s = b->s1;
					b->s1 = b->s2;
					b->s2 = s;
					n = 0;
				} else {
					n = 1;
				}
				uint8_t cc = cmp_cc[c][n];
				emit_u8(0x0f);
				emit_u8((uint8_t)(0x80u | cc));
				uint32_t disp_off = text_pos();
				emit_u32(0);
				ef_add_fixup(&e, disp_off, text_pos(), b->s2->id, 1, cc);
				goto Jmp;
			}
			die("elf: unhandled jump %d", b->jmp.type);
		}
		}
		l->limit = e.nfixups;
		if (exclusive_sec && !E0.is_coff && b->loop > 1 && l->first < l->limit) {
			BrFixup *f = e.fixups + l->first;
			if (f->is_cond && f->target_bid <= b->id) {
				/* Anchor the section so linking cannot flip bit 4.
				 * Keep relocatable operands outside the fused span. */
				Sec *ts = &E0.secs[E0.cur_text_sec];
				if (ts->align < 32)
					ts->align = 32;
				uint32_t start = f->disp_off - 2;
				if (e.fus_end == start && e.fus_start >= l->start
				&& (!ts->nrelocs || ts->relocs[ts->nrelocs-1].offset < e.fus_start))
					start = e.fus_start;
				f->guard_len = (uint8_t)(f->next_pc - start);
			}
		}
		l->end = text_pos();
	}

	if (exclusive_sec && e.nfixups > 0) {
		relaxloops(fn, &e, layout);
	} else {
		uint8_t *code = text_buf()->data;
		/* Patch branch rel32 displacements */
		for (size_t k = 0; k < e.nfixups; k++) {
			BrFixup *f = &e.fixups[k];
			int64_t diff = (int64_t)blk_off[f->target_bid] - (int64_t)f->next_pc;
			if (!fits_i32(diff))
				die("elf: branch out of 2GB range in %s", fn->name);
			patch_u32(code + f->disp_off, (uint32_t)(int32_t)diff);
		}
		/* Patch inline jump table entries */
		for (size_t k = 0; k < e.njtfixups; k++) {
			JtblFixup *jf = &e.jtfixups[k];
			int64_t diff = (int64_t)blk_off[jf->target_bid] - (int64_t)jf->tbl_base_off;
			if (!fits_i32(diff))
				die("elf: jtbl offset out of range in %s", fn->name);
			patch_u32(code + jf->entry_off, (uint32_t)(int32_t)diff);
		}
		/* Patch threaded jtbl lea displacements */
		for (Blk *b = fn->start; b; b = b->link) {
			LayoutBlock *l = &layout[b->id];
			if (l->has_jtbl == 2) {
				assert(layout[l->jtbl_owner_bid].has_jtbl == 1);
				int64_t diff = (int64_t)layout[l->jtbl_owner_bid].jtbl_base_off
					- (int64_t)(l->jtbl_lea_off + 4u);
				if (!fits_i32(diff))
					die("elf: jtbl lea out of range in %s", fn->name);
				patch_u32(code + l->jtbl_lea_off, (uint32_t)(int32_t)diff);
			}
		}
	}

	uint64_t fn_size = sec_size(&E0.secs[E0.cur_text_sec]) - fn_start;
	E0.syms[fn_sym].size = fn_size;
	if (E0.is_coff && e.framed && win_seh)
		coff_emit_fn_seh(&e, E0.cur_text_sec, fn_start, fn_size);

	free(layout);
	free(blk_off);
	free(e.fixups);
	free(e.jtfixups);
}

void
amd64_coff_fn(Fn *fn)
{
	amd64_elf_fn(fn);
}

/* ---- Data section emission ---- */

static int
resolve_custom_sec(const char *sec_str, const char *secf_str)
{
	char name[128];
	const char *p = sec_str;
	if (*p == '"')
		p++;
	size_t i = 0;
	while (*p && *p != '"' && *p != ',' && i + 1 < sizeof name)
		name[i++] = *p++;
	name[i] = '\0';

	if (strcmp(name, ".text") == 0)   return SEC_TEXT;
	if (strcmp(name, ".rodata") == 0) return SEC_RODATA;
	if (strcmp(name, ".data") == 0)   return SEC_DATA;
	if (strcmp(name, ".bss") == 0)    return SEC_BSS;
	if (strcmp(name, ".tdata") == 0)  return SEC_TDATA;
	if (strcmp(name, ".tbss") == 0)   return SEC_TBSS;

	for (size_t k = 0; k < E0.nsecs; k++) {
		if (strcmp(E0.secs[k].name, name) == 0)
			return (int)k;
	}

	uint64_t flags = SHF_ALLOC;
	if (secf_str) {
		for (const char *q = secf_str; *q; q++) {
			if (*q == 'w') flags |= SHF_WRITE;
			if (*q == 'x') flags |= SHF_EXECINSTR;
			if (*q == 'T') flags |= SHF_TLS;
		}
	} else {
		flags |= SHF_WRITE;
	}
	return add_sec(name, SHT_PROGBITS, flags, 1, 0);
}

static void
emit_ascii_str(Buf *b, const char *s)
{
	size_t len = strlen(s);
	const char *p = s;
	const char *end = s + len;
	if (len >= 2 && s[0] == '"' && s[len - 1] == '"') {
		p++;
		end--;
	}
	while (p < end) {
		if (*p == '\\' && p + 1 < end) {
			p++;
			switch (*p) {
			case 'n':  buf_put_u8(b, '\n'); p++; break;
			case 't':  buf_put_u8(b, '\t'); p++; break;
			case 'r':  buf_put_u8(b, '\r'); p++; break;
			case 'b':  buf_put_u8(b, '\b'); p++; break;
			case 'f':  buf_put_u8(b, '\f'); p++; break;
			case 'v':  buf_put_u8(b, '\v'); p++; break;
			case 'a':  buf_put_u8(b, '\a'); p++; break;
			case '\\': buf_put_u8(b, '\\'); p++; break;
			case '"':  buf_put_u8(b, '"');  p++; break;
			case '\'': buf_put_u8(b, '\''); p++; break;
			case 'x': {
				p++;
				uint32_t v = 0;
				while (p < end) {
					char c = *p;
					if (c >= '0' && c <= '9') v = (v << 4) | (uint32_t)(c - '0');
					else if (c >= 'a' && c <= 'f') v = (v << 4) | (uint32_t)(c - 'a' + 10);
					else if (c >= 'A' && c <= 'F') v = (v << 4) | (uint32_t)(c - 'A' + 10);
					else break;
					p++;
				}
				buf_put_u8(b, (uint8_t)v);
				break;
			}
			default:
				if (*p >= '0' && *p <= '7') {
					uint32_t v = 0;
					for (int d = 0; d < 3 && p < end && *p >= '0' && *p <= '7'; d++, p++)
						v = (v << 3) | (uint32_t)(*p - '0');
					buf_put_u8(b, (uint8_t)v);
				} else {
					buf_put_u8(b, (uint8_t)*p++);
				}
				break;
			}
		} else {
			buf_put_u8(b, (uint8_t)*p++);
		}
	}
}

/* These are compiler-generated, unnamed string literals in the source language. */
static int
is_literal_label(const char *name)
{
	const char *digits, *end;
	int header;

	if (strncmp(name, "pion_str_", 9) == 0) {
		digits = name + 9;
		header = 1;
	} else if (strncmp(name, "pion_cstr_", 10) == 0) {
		digits = name + 10;
		header = 0;
	} else
		return 0;
	for (end = digits; *end >= '0' && *end <= '9'; end++)
		;
	return end != digits && (header ? strcmp(end, "_hdr") == 0 : *end == 0);
}

static int
is_rodata_sec_str(const char *sec_str)
{
	if (!sec_str)
		return 0;
	return strcmp(sec_str, ".rodata") == 0 || strcmp(sec_str, "\".rodata\"") == 0;
}

static int
coff_add_sec(const char *name, uint32_t coff_flags, uint64_t align, int is_nobits)
{
	int idx = add_sec(name, 0, 0, align, is_nobits);
	E0.secs[idx].coff_flags = coff_flags;
	return idx;
}

static int
coff_shared_sec(int *slot, const char *name, uint32_t flags, uint64_t align, int is_nobits)
{
	if (*slot < 0)
		*slot = coff_add_sec(name, flags, align, is_nobits);
	return *slot;
}

static int
coff_resolve_custom_sec(const char *sec_str, const char *secf_str, int is_code)
{
	const char *p = sec_str;
	size_t len = strlen(p);
	if (len >= 2 && p[0] == '"' && p[len - 1] == '"') {
		p++;
		len -= 2;
	}
	char *nm = emalloc(len + 1);
	memcpy(nm, p, len);
	nm[len] = '\0';
	for (size_t k = 0; k < E0.nsecs; k++) {
		if (E0.secs[k].coff_comdat_sel != 0)
			continue;
		if (strcmp(E0.secs[k].name, nm) == 0) {
			free(nm);
			return (int)k;
		}
	}
	uint32_t flags;
	if (is_code || (secf_str && strchr(secf_str, 'x'))) {
		flags = IMAGE_SCN_CNT_CODE | IMAGE_SCN_MEM_EXECUTE | IMAGE_SCN_MEM_READ;
		if (secf_str && strchr(secf_str, 'w'))
			flags |= IMAGE_SCN_MEM_WRITE;
	} else {
		flags = IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ;
		if (secf_str) {
			if (strchr(secf_str, 'w'))
				flags |= IMAGE_SCN_MEM_WRITE;
		} else if (strncmp(nm, ".rdata", 6) != 0 && strncmp(nm, ".rodata", 7) != 0) {
			flags |= IMAGE_SCN_MEM_WRITE;
		}
	}
	int idx = coff_add_sec(nm, flags, is_code ? 16 : 1, 0);
	free(nm);
	return idx;
}

/* A weak data definition is one of several identical copies across objects:
 * the linker keeps any one (IMAGE_COMDAT_SELECT_ANY). */
static uint8_t
coff_dat_comdat_sel(void)
{
	return E0.dat_lnk.weak ? IMAGE_COMDAT_SELECT_ANY : IMAGE_COMDAT_SELECT_NODUPLICATES;
}

static int
coff_dat_open_sec(int default_sec)
{
	if (E0.dat_lnk.thread)
		die("coff: thread-local data unsupported on amd64_win");
	uint64_t al = E0.dat_lnk.align > 0 ? (uint64_t)E0.dat_lnk.align : 1ULL;
	int is_named = (E0.dat_name && E0.dat_name[0] != '"' && E0.dat_name[0] != '\0');
	int is_rodata = E0.dat_sec_str && !E0.dat_secf_str && is_rodata_sec_str(E0.dat_sec_str);
	int sec_idx;

	if (is_rodata) {
		uint32_t fl = IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ;
		if (is_named) {
			sec_idx = coff_add_sec(".rdata", fl | IMAGE_SCN_LNK_COMDAT, al, 0);
			E0.secs[sec_idx].coff_comdat_sel = coff_dat_comdat_sel();
		} else {
			sec_idx = coff_shared_sec(&E0.coff_rdata_sec, ".rdata", fl, al, 0);
		}
	} else if (E0.dat_sec_str) {
		sec_idx = coff_resolve_custom_sec(E0.dat_sec_str, E0.dat_secf_str, 0);
	} else if (default_sec == SEC_BSS) {
		uint32_t fl = IMAGE_SCN_CNT_UNINITIALIZED_DATA | IMAGE_SCN_MEM_READ | IMAGE_SCN_MEM_WRITE;
		if (is_named) {
			sec_idx = coff_add_sec(".bss", fl | IMAGE_SCN_LNK_COMDAT, al, 1);
			E0.secs[sec_idx].coff_comdat_sel = coff_dat_comdat_sel();
		} else {
			sec_idx = coff_shared_sec(&E0.coff_bss_sec, ".bss", fl, al, 1);
		}
	} else {
		uint32_t fl = IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ | IMAGE_SCN_MEM_WRITE;
		if (is_named) {
			sec_idx = coff_add_sec(".data", fl | IMAGE_SCN_LNK_COMDAT, al, 0);
			E0.secs[sec_idx].coff_comdat_sel = coff_dat_comdat_sel();
		} else {
			sec_idx = coff_shared_sec(&E0.coff_data_sec, ".data", fl, al, 0);
		}
	}

	sec_align(sec_idx, al);
	E0.dat_start_off = sec_size(&E0.secs[sec_idx]);
	E0.dat_sym_idx = sym_define(E0.dat_name, sec_idx, E0.dat_start_off, E0.dat_lnk.export, STT_OBJECT);
	if (E0.dat_lnk.weak)
		E0.syms[E0.dat_sym_idx].is_weak = 1;
	if (E0.secs[sec_idx].coff_comdat_sel == IMAGE_COMDAT_SELECT_NODUPLICATES ||
	    E0.secs[sec_idx].coff_comdat_sel == IMAGE_COMDAT_SELECT_ANY)
		E0.secs[sec_idx].coff_comdat_sym = (int)E0.dat_sym_idx;
	return sec_idx;
}

static int
dat_open_sec(int default_sec)
{
	if (E0.is_coff)
		return coff_dat_open_sec(default_sec);
	int sec_idx = default_sec;
	uint64_t al = E0.dat_lnk.align > 0 ? (uint64_t)E0.dat_lnk.align : 1ULL;
	int use_default = 1;

	if (E0.dat_sec_str) {
		if (!E0.dat_secf_str && !E0.dat_lnk.thread && !E0.dat_lnk.common &&
		    is_rodata_sec_str(E0.dat_sec_str)) {
			default_sec = SEC_RODATA;
			sec_idx = SEC_RODATA;
		} else {
			sec_idx = resolve_custom_sec(E0.dat_sec_str, E0.dat_secf_str);
			use_default = 0;
		}
	}
	if (use_default && !E0.dat_lnk.thread && !E0.dat_lnk.common &&
	    E0.dat_name && E0.dat_name[0] != '\0' &&
	    (default_sec == SEC_RODATA || default_sec == SEC_DATA || default_sec == SEC_BSS)) {
		char sname[224];
		if (default_sec == SEC_RODATA) {
			make_subsec_name(sname, sizeof sname, ".rodata.", E0.dat_name);
			sec_idx = add_sec(sname, SHT_PROGBITS, SHF_ALLOC, al, 0);
		} else if (default_sec == SEC_DATA) {
			make_subsec_name(sname, sizeof sname, ".data.", E0.dat_name);
			sec_idx = add_sec(sname, SHT_PROGBITS, SHF_ALLOC | SHF_WRITE, al, 0);
		} else {
			make_subsec_name(sname, sizeof sname, ".bss.", E0.dat_name);
			sec_idx = add_sec(sname, SHT_NOBITS, SHF_ALLOC | SHF_WRITE, al, 1);
		}
		if ((default_sec == SEC_RODATA || default_sec == SEC_DATA) &&
		    !E0.dat_lnk.export && !E0.dat_lnk.weak)
			E0.secs[sec_idx].private_literal = is_literal_label(E0.dat_name);
	}

	sec_align(sec_idx, al);
	E0.dat_start_off = sec_size(&E0.secs[sec_idx]);
	uint8_t st_type = E0.dat_lnk.thread ? STT_TLS : STT_OBJECT;
	E0.dat_sym_idx = sym_define(E0.dat_name, sec_idx, E0.dat_start_off, E0.dat_lnk.export, st_type);
	if (E0.dat_lnk.weak)
		E0.syms[E0.dat_sym_idx].is_weak = 1;
	return sec_idx;
}

void
amd64_elf_dat(Dat *d)
{
	switch (d->type) {
	case DStart:
		free(E0.dat_name);
		free(E0.dat_sec_str);
		free(E0.dat_secf_str);
		E0.dat_name = emalloc(strlen(d->name) + 1);
		strcpy(E0.dat_name, d->name);
		E0.dat_lnk = *d->lnk;
		E0.dat_sec_str = d->lnk->sec ? emalloc(strlen(d->lnk->sec) + 1) : 0;
		if (E0.dat_sec_str) strcpy(E0.dat_sec_str, d->lnk->sec);
		E0.dat_secf_str = d->lnk->secf ? emalloc(strlen(d->lnk->secf) + 1) : 0;
		if (E0.dat_secf_str) strcpy(E0.dat_secf_str, d->lnk->secf);
		E0.dat_sec_idx = -1;
		E0.dat_zero = 0;
		E0.dat_sym_idx = SYM_NONE;
		E0.dat_start_off = 0;
		break;

	case DEnd:
		if (E0.dat_lnk.common) {
			if (E0.dat_zero == -1)
				die("elf: invalid common data definition");
			uint32_t idx = sym_ref_qbe(E0.dat_name);
			SymEnt *e = &E0.syms[idx];
			e->defined = 0;
			e->is_common = 1;
			e->is_export = 1;
			e->st_type = STT_OBJECT;
			e->offset = E0.dat_lnk.align > 0 ? (uint64_t)E0.dat_lnk.align : 1ULL;
			e->size = (uint64_t)E0.dat_zero;
		} else if (E0.dat_zero != -1) {
			int def_sec = E0.dat_lnk.thread ? SEC_TBSS : SEC_BSS;
			int sec_idx = dat_open_sec(def_sec);
			Sec *s = &E0.secs[sec_idx];
			if (s->is_nobits)
				s->nb_size += (uint64_t)E0.dat_zero;
			else
				buf_put_zeros(&s->buf, (size_t)E0.dat_zero);
			if (E0.dat_sym_idx != SYM_NONE)
				E0.syms[E0.dat_sym_idx].size = (uint64_t)E0.dat_zero;
		} else if (E0.dat_sym_idx != SYM_NONE && E0.dat_sec_idx >= 0) {
			E0.syms[E0.dat_sym_idx].size =
				sec_size(&E0.secs[E0.dat_sec_idx]) - E0.dat_start_off;
		}
		free(E0.dat_name); E0.dat_name = 0;
		free(E0.dat_sec_str); E0.dat_sec_str = 0;
		free(E0.dat_secf_str); E0.dat_secf_str = 0;
		break;

	case DZ:
		if (E0.dat_zero != -1) {
			E0.dat_zero += d->u.num;
		} else {
			buf_put_zeros(&E0.secs[E0.dat_sec_idx].buf, (size_t)d->u.num);
		}
		break;

	default:
		if (E0.dat_zero != -1) {
			int def_sec = E0.dat_lnk.thread ? SEC_TDATA : SEC_DATA;
			E0.dat_sec_idx = dat_open_sec(def_sec);
			if (E0.dat_zero > 0)
				buf_put_zeros(&E0.secs[E0.dat_sec_idx].buf, (size_t)E0.dat_zero);
			E0.dat_zero = -1;
		}
		if (d->isstr) {
			if (d->type != DB)
				err("strings only supported for 'b' currently");
			emit_ascii_str(&E0.secs[E0.dat_sec_idx].buf, d->u.str);
		} else if (d->isref) {
			uint32_t sym = sym_ref_qbe(d->u.ref.name);
			uint64_t off = (uint64_t)E0.secs[E0.dat_sec_idx].buf.len;
			if (d->type == DL) {
				if (E0.is_coff) {
					sec_add_reloc(E0.dat_sec_idx, off, sym, IMAGE_REL_AMD64_ADDR64, 0);
					buf_put_u64(&E0.secs[E0.dat_sec_idx].buf, (uint64_t)d->u.ref.off);
				} else {
					sec_add_reloc(E0.dat_sec_idx, off, sym, R_X86_64_64, d->u.ref.off);
					buf_put_u64(&E0.secs[E0.dat_sec_idx].buf, 0);
				}
			} else if (d->type == DW) {
				if (E0.is_coff) {
					if (!fits_i32(d->u.ref.off))
						die("coff: 32-bit data ref addend out of range");
					sec_add_reloc(E0.dat_sec_idx, off, sym, IMAGE_REL_AMD64_ADDR32, 0);
					buf_put_u32(&E0.secs[E0.dat_sec_idx].buf, (uint32_t)(int32_t)d->u.ref.off);
				} else {
					sec_add_reloc(E0.dat_sec_idx, off, sym, R_X86_64_32, d->u.ref.off);
					buf_put_u32(&E0.secs[E0.dat_sec_idx].buf, 0);
				}
			} else {
				die("elf: unsupported ref data width %d", d->type);
			}
		} else {
			Buf *b = &E0.secs[E0.dat_sec_idx].buf;
			switch (d->type) {
			case DB: buf_put_u8(b, (uint8_t)d->u.num); break;
			case DH: buf_put_u16(b, (uint16_t)d->u.num); break;
			case DW: buf_put_u32(b, (uint32_t)d->u.num); break;
			case DL: buf_put_u64(b, (uint64_t)d->u.num); break;
			default: die("elf: unexpected dat type %d", d->type);
			}
		}
		break;
	}
}

void
amd64_coff_dat(Dat *d)
{
	amd64_elf_dat(d);
}

/* ---- Stashed floating-point literal pool ---- */

static void
emit_stash_cb(int id, bits n, int size, void *ctx)
{
	(void)ctx;
	char name[64];
	snprintf(name, sizeof name, "\"%sfp%d\"", T.asloc, id);
	int rsec = E0.is_coff
		? coff_shared_sec(&E0.coff_rdata_sec, ".rdata",
			IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ, (uint64_t)size, 0)
		: SEC_RODATA;
	sec_align(rsec, (uint64_t)size);
	uint64_t off = sec_size(&E0.secs[rsec]);
	uint32_t sym = sym_define(name, rsec, off, 0, STT_OBJECT);
	E0.syms[sym].size = (uint64_t)size;
	if (size == 16) {
		buf_put_u64(&E0.secs[rsec].buf, (uint64_t)n);
		buf_put_u64(&E0.secs[rsec].buf, 0);
	} else if (size == 8) {
		buf_put_u64(&E0.secs[rsec].buf, (uint64_t)n);
	} else {
		buf_put_u32(&E0.secs[rsec].buf, (uint32_t)n);
	}
}

/* ---- Public lifecycle ---- */

static void
elf_free_state(void)
{
	for (size_t i = 0; i < E0.nsecs; i++) {
		free(E0.secs[i].name);
		free(E0.secs[i].buf.data);
		free(E0.secs[i].relocs);
	}
	free(E0.secs);
	for (size_t i = 0; i < E0.nsyms; i++)
		free(E0.syms[i].name);
	free(E0.syms);
	free(E0.sym_ht);
	free(E0.dat_name);
	free(E0.dat_sec_str);
	free(E0.dat_secf_str);
	memset(&E0, 0, sizeof E0);
}

void
amd64_elf_begin(void)
{
	memset(&E0, 0, sizeof E0);
	E0.is_coff = 0;
	add_sec(".text",   SHT_PROGBITS, SHF_ALLOC | SHF_EXECINSTR, 16, 0);
	add_sec(".rodata", SHT_PROGBITS, SHF_ALLOC,                  1, 0);
	add_sec(".data",   SHT_PROGBITS, SHF_ALLOC | SHF_WRITE,      1, 0);
	add_sec(".bss",    SHT_NOBITS,   SHF_ALLOC | SHF_WRITE,      1, 1);
	add_sec(".tdata",  SHT_PROGBITS, SHF_ALLOC | SHF_WRITE | SHF_TLS, 1, 0);
	add_sec(".tbss",   SHT_NOBITS,   SHF_ALLOC | SHF_WRITE | SHF_TLS, 1, 1);
	E0.cur_text_sec = SEC_TEXT;
}

void
amd64_coff_begin(void)
{
	memset(&E0, 0, sizeof E0);
	E0.is_coff = 1;
	E0.coff_rdata_sec = -1;
	E0.coff_data_sec = -1;
	E0.coff_bss_sec = -1;
	E0.coff_pdata_sec = -1;
	E0.coff_xdata_sec = -1;
	E0.cur_text_sec = -1;
}

static uint32_t
strtab_add(Buf *st, const char *s)
{
	uint32_t off = (uint32_t)st->len;
	buf_put(st, s, strlen(s) + 1);
	return off;
}

static int
is_pion_internal_sym(const char *n)
{
	return strncmp(n, "pion_pkg_", 9) == 0 ||
		strncmp(n, "pion_const_", 11) == 0 ||
		strncmp(n, "pion_init_consts_", 17) == 0 ||
		strncmp(n, "pion_fn_", 8) == 0 ||
		strncmp(n, "pion_drop_", 10) == 0 ||
		strncmp(n, "pion_wrap_", 10) == 0 ||
		strncmp(n, "pion_vtable_", 12) == 0 ||
		strncmp(n, "pion_eq_", 8) == 0 ||
		strncmp(n, "pion_freeze_", 12) == 0;
}

void
amd64_elf_finish(FILE *outf)
{
	iterstash(emit_stash_cb, 0);

	/*
	 * Assign ELF section indices:
	 *   0: NULL
	 *   1..: active content sections (always include .text)
	 *   then: .note.GNU-stack
	 *   then: .rela.<sec> for each active section with relocs
	 *   then: .symtab, .strtab, .shstrtab, .llvm_addrsig
	 *   then: .symtab_shndx (only when the count reaches SHN_LORESERVE)
	 */
	Buf shstrtab = { 0 };
	buf_put_u8(&shstrtab, 0);

	uint32_t shndx = 1;
	for (size_t i = 0; i < E0.nsecs; i++) {
		Sec *s = &E0.secs[i];
		if (sec_size(s) > 0 || s->has_sym || i == SEC_TEXT) {
			s->out_shndx = shndx++;
			/* The section name is also the suffix of its relocation section name. */
			if (s->nrelocs) {
				s->rela_sh_name_off = (uint32_t)shstrtab.len;
				buf_put(&shstrtab, ".rela", sizeof ".rela" - 1);
			}
			s->sh_name_off = strtab_add(&shstrtab, s->name);
		} else {
			s->out_shndx = 0;
		}
	}

	uint32_t gnu_stack_shndx = shndx++;
	uint32_t gnu_stack_name = strtab_add(&shstrtab, ".note.GNU-stack");

	uint32_t n_rela_secs = 0;
	for (size_t i = 0; i < E0.nsecs; i++) {
		Sec *s = &E0.secs[i];
		if (s->out_shndx && s->nrelocs > 0) {
			shndx++;
			n_rela_secs++;
		}
	}

	uint32_t symtab_shndx = shndx++;
	uint32_t symtab_name = strtab_add(&shstrtab, ".symtab");
	uint32_t strtab_shndx = shndx++;
	uint32_t strtab_name = strtab_add(&shstrtab, ".strtab");
	uint32_t shstrtab_shndx = shndx++;
	uint32_t shstrtab_name = strtab_add(&shstrtab, ".shstrtab");
	uint32_t addrsig_shndx = shndx++;
	uint32_t addrsig_name = strtab_add(&shstrtab, ".llvm_addrsig");

	int need_xindex = (shndx >= SHN_LORESERVE);
	uint32_t symtab_shndx_name = 0;
	if (need_xindex) {
		shndx++;
		symtab_shndx_name = strtab_add(&shstrtab, ".symtab_shndx");
	}
	uint32_t total_shnum = shndx;

	/* Sort symbols: STB_LOCAL first, then STB_GLOBAL (defined, common, undef) */
	uint32_t *order = emalloc((E0.nsyms ? E0.nsyms : 1) * sizeof *order);
	uint32_t *old_to_new = emalloc((E0.nsyms ? E0.nsyms : 1) * sizeof *old_to_new);
	uint32_t nlocal = 0;
	uint32_t pos = 0;

	/* A local STT_FILE symbol with a fixed name heads the locals whenever there
	 * are any: without one, GNU ld names the input object's locals after its
	 * file name, and Pion objects are named by CAS key, so two byte-identical
	 * objects with different keys would link into different executables. */
	uint32_t fsym = 0;
	for (size_t i = 0; i < E0.nsyms; i++)
		if (E0.syms[i].defined && !sym_is_global(&E0.syms[i]))
			fsym = 1;
	uint32_t base = 1u + fsym;

	/* Entry 0 in .symtab is STN_UNDEF; real symbols start at index `base` */
	for (size_t i = 0; i < E0.nsyms; i++) {
		if (E0.syms[i].defined && !sym_is_global(&E0.syms[i])) {
			old_to_new[i] = base + pos;
			order[pos++] = (uint32_t)i;
			nlocal++;
		}
	}
	for (size_t i = 0; i < E0.nsyms; i++) {
		if (E0.syms[i].defined && sym_is_global(&E0.syms[i])) {
			old_to_new[i] = base + pos;
			order[pos++] = (uint32_t)i;
		}
	}
	for (size_t i = 0; i < E0.nsyms; i++) {
		if (!E0.syms[i].defined) {
			old_to_new[i] = base + pos;
			order[pos++] = (uint32_t)i;
		}
	}

	uint32_t total_syms = base + pos;
	uint32_t first_global = base + nlocal;

	Buf strtab = { 0 };
	buf_put_u8(&strtab, 0);

	Elf64_Sym *esyms = calloc(total_syms, sizeof *esyms);
	uint32_t *xshndx = need_xindex ? calloc(total_syms, sizeof *xshndx) : 0;
	if (!esyms || (need_xindex && !xshndx))
		die("elf: out of memory");
	if (fsym) {
		esyms[1].st_name = strtab_add(&strtab, "pion");
		esyms[1].st_info = ELF64_ST_INFO(STB_LOCAL, STT_FILE);
		esyms[1].st_shndx = SHN_ABS;
	}

	for (uint32_t ni = 0; ni < pos; ni++) {
		SymEnt *e = &E0.syms[order[ni]];
		uint32_t out_idx = base + ni;
		Elf64_Sym *es = &esyms[out_idx];
		/* The address of a private literal occupying its own entire input
		 * section is exactly the section base. Keep the relocation index,
		 * addend and section identity, and let the linker omit its label.
		 * Only S + A relocations refer to it (see sec_add_reloc). */
		if (e->defined && !sym_is_global(e) && !e->keep_name && e->st_type == STT_OBJECT &&
		    E0.secs[e->sec_idx].private_literal && e->offset == 0 &&
		    e->size == E0.secs[e->sec_idx].buf.len) {
			uint32_t sidx = E0.secs[e->sec_idx].out_shndx;
			es->st_info = ELF64_ST_INFO(STB_LOCAL, STT_SECTION);
			if (sidx >= SHN_LORESERVE) {
				es->st_shndx = SHN_XINDEX;
				xshndx[out_idx] = sidx;
			} else {
				es->st_shndx = (uint16_t)sidx;
			}
			continue;
		}
		es->st_name = strtab_add(&strtab, e->name);
		if (e->defined) {
			Sec *s = &E0.secs[e->sec_idx];
			uint32_t sidx = s->out_shndx;
			uint8_t bind = e->is_weak ? STB_WEAK : (e->is_export ? STB_GLOBAL : STB_LOCAL);
			es->st_info = ELF64_ST_INFO(bind, e->st_type);
			/* ELF64 STB_WEAK + STV_HIDDEN pairs with per-function `.text.<sym>`
			 * and default `--gc-sections` to reclaim unselected weak copies. */
			if (e->is_weak || (e->is_export && is_pion_internal_sym(e->name)))
				es->st_other = 2; /* STV_HIDDEN */
			if (sidx >= SHN_LORESERVE) {
				es->st_shndx = SHN_XINDEX;
				xshndx[out_idx] = sidx;
			} else {
				es->st_shndx = (uint16_t)sidx;
			}
			es->st_value = e->offset;
			es->st_size = e->size;
		} else if (e->is_common) {
			es->st_info = ELF64_ST_INFO(STB_GLOBAL, e->st_type);
			es->st_shndx = SHN_COMMON;
			es->st_value = e->offset; /* alignment */
			es->st_size = e->size;
		} else {
			es->st_info = ELF64_ST_INFO(STB_GLOBAL, STT_NOTYPE);
			es->st_shndx = SHN_UNDEF;
			es->st_value = 0;
			es->st_size = 0;
		}
	}

	/* Address-significance table (SHT_LLVM_ADDRSIG), as ULEB128 final .symtab
	 * indices: every symbol defined in a non-executable section (data and
	 * string literals keep distinct addresses under physical_equal), plus
	 * every symbol, defined here or not, that a relocation other than a direct
	 * call (R_X86_64_PLT32) refers to: a function whose address is taken
	 * (a named function value's header, a vtable, c_fn_ptr) keeps its own
	 * address, since physical_equal tells distinct named functions apart even
	 * with identical bodies. Code reached only through calls may be folded by
	 * lld/mold `--icf=safe`. SHF_EXCLUDE keeps it out of every linked image. */
	Buf addrsig = { 0 };
	{
		uint8_t *sec_exec = calloc(total_shnum, 1);
		uint8_t *sig = calloc(total_syms, 1);
		if (!sec_exec || !sig)
			die("elf: out of memory");
		for (size_t i = 0; i < E0.nsecs; i++) {
			Sec *s = &E0.secs[i];
			if (!s->out_shndx)
				continue;
			if (s->flags & SHF_EXECINSTR)
				sec_exec[s->out_shndx] = 1;
			for (size_t r = 0; r < s->nrelocs; r++) {
				Reloc *rel = &s->relocs[r];
				if (rel->type != R_X86_64_PLT32)
					sig[old_to_new[rel->sym_idx]] = 1;
			}
		}
		for (uint32_t k = 1; k < total_syms; k++) {
			uint32_t shn = esyms[k].st_shndx;
			if (shn == SHN_XINDEX)
				shn = xshndx[k];
			else if (shn >= SHN_LORESERVE)
				shn = SHN_UNDEF;
			if (shn != SHN_UNDEF && shn < total_shnum && !sec_exec[shn])
				sig[k] = 1;
			if (!sig[k])
				continue;
			uint32_t v = k;
			do {
				uint8_t c = v & 0x7f;
				v >>= 7;
				buf_put_u8(&addrsig, v ? (uint8_t)(c | 0x80) : c);
			} while (v);
		}
		free(sig);
		free(sec_exec);
	}

	/* File layout */
	uint64_t file_pos = sizeof(Elf64_Ehdr);

	for (size_t i = 0; i < E0.nsecs; i++) {
		Sec *s = &E0.secs[i];
		if (!s->out_shndx)
			continue;
		if (s->is_nobits) {
			s->fileoff = file_pos;
		} else {
			file_pos = align_up(file_pos, s->align);
			s->fileoff = file_pos;
			file_pos += s->buf.len;
		}
	}

	uint64_t gnu_stack_off = file_pos;

	for (size_t i = 0; i < E0.nsecs; i++) {
		Sec *s = &E0.secs[i];
		if (!s->out_shndx || s->nrelocs == 0)
			continue;
		file_pos = align_up(file_pos, 8);
		s->rela_fileoff = file_pos;
		file_pos += s->nrelocs * sizeof(Elf64_Rela);
	}

	file_pos = align_up(file_pos, 8);
	uint64_t symtab_off = file_pos;
	file_pos += (uint64_t)total_syms * sizeof(Elf64_Sym);

	uint64_t strtab_off = file_pos;
	file_pos += strtab.len;

	uint64_t shstrtab_off = file_pos;
	file_pos += shstrtab.len;

	uint64_t xshndx_off = 0;
	if (need_xindex) {
		file_pos = align_up(file_pos, 4);
		xshndx_off = file_pos;
		file_pos += (uint64_t)total_syms * sizeof(uint32_t);
	}

	uint64_t addrsig_off = file_pos;
	file_pos += addrsig.len;

	file_pos = align_up(file_pos, 8);
	uint64_t shoff = file_pos;
	uint64_t total_file_size = shoff + (uint64_t)total_shnum * sizeof(Elf64_Shdr);

	/* Assemble output image in memory */
	Buf out = { 0 };
	buf_reserve(&out, (size_t)total_file_size);

	Elf64_Ehdr ehdr;
	memset(&ehdr, 0, sizeof ehdr);
	ehdr.e_ident[0] = 0x7f;
	ehdr.e_ident[1] = 'E';
	ehdr.e_ident[2] = 'L';
	ehdr.e_ident[3] = 'F';
	ehdr.e_ident[4] = ELFCLASS64;
	ehdr.e_ident[5] = ELFDATA2LSB;
	ehdr.e_ident[6] = EV_CURRENT;
	ehdr.e_ident[7] = ELFOSABI_NONE;
	ehdr.e_type = ET_REL;
	ehdr.e_machine = EM_X86_64;
	ehdr.e_version = EV_CURRENT;
	ehdr.e_shoff = shoff;
	ehdr.e_ehsize = sizeof(Elf64_Ehdr);
	ehdr.e_shentsize = sizeof(Elf64_Shdr);
	ehdr.e_shnum = (total_shnum >= SHN_LORESERVE) ? 0u : (uint16_t)total_shnum;
	ehdr.e_shstrndx = (shstrtab_shndx >= SHN_LORESERVE) ? SHN_XINDEX : (uint16_t)shstrtab_shndx;
	buf_put(&out, &ehdr, sizeof ehdr);

	/* Write section contents */
	for (size_t i = 0; i < E0.nsecs; i++) {
		Sec *s = &E0.secs[i];
		if (!s->out_shndx || s->is_nobits)
			continue;
		if (out.len < s->fileoff)
			buf_put_zeros(&out, (size_t)(s->fileoff - out.len));
		buf_put(&out, s->buf.data, s->buf.len);
	}

	/* Write .rela.* sections */
	for (size_t i = 0; i < E0.nsecs; i++) {
		Sec *s = &E0.secs[i];
		if (!s->out_shndx || s->nrelocs == 0)
			continue;
		if (out.len < s->rela_fileoff)
			buf_put_zeros(&out, (size_t)(s->rela_fileoff - out.len));
		for (size_t r = 0; r < s->nrelocs; r++) {
			Reloc *rel = &s->relocs[r];
			Elf64_Rela er;
			er.r_offset = rel->offset;
			er.r_info = ELF64_R_INFO(old_to_new[rel->sym_idx], rel->type);
			er.r_addend = rel->addend;
			buf_put(&out, &er, sizeof er);
		}
	}

	/* Write .symtab, .strtab, .shstrtab, optional .symtab_shndx */
	if (out.len < symtab_off)
		buf_put_zeros(&out, (size_t)(symtab_off - out.len));
	buf_put(&out, esyms, (size_t)total_syms * sizeof(Elf64_Sym));
	buf_put(&out, strtab.data, strtab.len);
	buf_put(&out, shstrtab.data, shstrtab.len);
	if (need_xindex) {
		if (out.len < xshndx_off)
			buf_put_zeros(&out, (size_t)(xshndx_off - out.len));
		buf_put(&out, xshndx, (size_t)total_syms * sizeof(uint32_t));
	}
	if (addrsig.len)
		buf_put(&out, addrsig.data, addrsig.len);

	/* Write Section Header Table */
	if (out.len < shoff)
		buf_put_zeros(&out, (size_t)(shoff - out.len));

	/* [0] SHT_NULL (carries extended sh_size / sh_link when >= SHN_LORESERVE) */
	Elf64_Shdr sh;
	memset(&sh, 0, sizeof sh);
	if (total_shnum >= SHN_LORESERVE)
		sh.sh_size = total_shnum;
	if (shstrtab_shndx >= SHN_LORESERVE)
		sh.sh_link = shstrtab_shndx;
	buf_put(&out, &sh, sizeof sh);

	/* Active content sections */
	for (size_t i = 0; i < E0.nsecs; i++) {
		Sec *s = &E0.secs[i];
		if (!s->out_shndx)
			continue;
		memset(&sh, 0, sizeof sh);
		sh.sh_name = s->sh_name_off;
		sh.sh_type = s->type;
		sh.sh_flags = s->flags;
		sh.sh_offset = s->fileoff;
		sh.sh_size = sec_size(s);
		sh.sh_addralign = s->align;
		buf_put(&out, &sh, sizeof sh);
	}

	/* .note.GNU-stack */
	memset(&sh, 0, sizeof sh);
	sh.sh_name = gnu_stack_name;
	sh.sh_type = SHT_PROGBITS;
	sh.sh_flags = 0;
	sh.sh_offset = gnu_stack_off;
	sh.sh_size = 0;
	sh.sh_addralign = 1;
	buf_put(&out, &sh, sizeof sh);
	(void)gnu_stack_shndx;

	/* .rela.* sections */
	for (size_t i = 0; i < E0.nsecs; i++) {
		Sec *s = &E0.secs[i];
		if (!s->out_shndx || s->nrelocs == 0)
			continue;
		memset(&sh, 0, sizeof sh);
		sh.sh_name = s->rela_sh_name_off;
		sh.sh_type = SHT_RELA;
		sh.sh_flags = SHF_INFO_LINK;
		sh.sh_offset = s->rela_fileoff;
		sh.sh_size = (uint64_t)s->nrelocs * sizeof(Elf64_Rela);
		sh.sh_link = symtab_shndx;
		sh.sh_info = s->out_shndx;
		sh.sh_addralign = 8;
		sh.sh_entsize = sizeof(Elf64_Rela);
		buf_put(&out, &sh, sizeof sh);
	}
	(void)n_rela_secs;

	/* .symtab */
	memset(&sh, 0, sizeof sh);
	sh.sh_name = symtab_name;
	sh.sh_type = SHT_SYMTAB;
	sh.sh_offset = symtab_off;
	sh.sh_size = (uint64_t)total_syms * sizeof(Elf64_Sym);
	sh.sh_link = strtab_shndx;
	sh.sh_info = first_global;
	sh.sh_addralign = 8;
	sh.sh_entsize = sizeof(Elf64_Sym);
	buf_put(&out, &sh, sizeof sh);

	/* .strtab */
	memset(&sh, 0, sizeof sh);
	sh.sh_name = strtab_name;
	sh.sh_type = SHT_STRTAB;
	sh.sh_offset = strtab_off;
	sh.sh_size = strtab.len;
	sh.sh_addralign = 1;
	buf_put(&out, &sh, sizeof sh);

	/* .shstrtab */
	memset(&sh, 0, sizeof sh);
	sh.sh_name = shstrtab_name;
	sh.sh_type = SHT_STRTAB;
	sh.sh_offset = shstrtab_off;
	sh.sh_size = shstrtab.len;
	sh.sh_addralign = 1;
	buf_put(&out, &sh, sizeof sh);

	/* .llvm_addrsig */
	memset(&sh, 0, sizeof sh);
	sh.sh_name = addrsig_name;
	sh.sh_type = SHT_LLVM_ADDRSIG;
	sh.sh_flags = SHF_EXCLUDE;
	sh.sh_offset = addrsig_off;
	sh.sh_size = addrsig.len;
	sh.sh_link = symtab_shndx;
	sh.sh_addralign = 1;
	buf_put(&out, &sh, sizeof sh);
	(void)addrsig_shndx;

	/* Optional .symtab_shndx (when total_shnum >= 0xff00) */
	if (need_xindex) {
		memset(&sh, 0, sizeof sh);
		sh.sh_name = symtab_shndx_name;
		sh.sh_type = SHT_SYMTAB_SHNDX;
		sh.sh_offset = xshndx_off;
		sh.sh_size = (uint64_t)total_syms * sizeof(uint32_t);
		sh.sh_link = symtab_shndx;
		sh.sh_addralign = 4;
		sh.sh_entsize = sizeof(uint32_t);
		buf_put(&out, &sh, sizeof sh);
	}

	if (fwrite(out.data, 1, out.len, outf) != out.len)
		die("elf: failed to write object file");

	/* Cleanup */
	free(out.data);
	free(addrsig.data);
	free(esyms);
	free(xshndx);
	free(strtab.data);
	free(shstrtab.data);
	free(order);
	free(old_to_new);
	elf_free_state();
}

/* ---- PE/COFF (standard & BIGOBJ) object writer for amd64_win ---- */

static uint32_t
coff_log2_align(uint64_t a)
{
	uint32_t lg = 0;
	while ((1ULL << lg) < a && lg < 13u)
		lg++;
	return lg;
}

static void
coff_encode_name8(const char *name, uint8_t out[8], Buf *strtab, int is_sec)
{
	size_t len = strlen(name);
	memset(out, 0, 8);
	if (len <= 8) {
		memcpy(out, name, len);
		return;
	}
	uint32_t off = (uint32_t)strtab->len;
	buf_put(strtab, name, len + 1);
	if (is_sec) {
		if (off > 9999999u)
			die("coff: string table offset exceeds section header /offset limit");
		char tmp[16];
		int n = snprintf(tmp, sizeof tmp, "/%u", off);
		memcpy(out, tmp, (size_t)(n <= 8 ? n : 8));
	} else {
		out[4] = (uint8_t)(off & 0xffu);
		out[5] = (uint8_t)((off >> 8) & 0xffu);
		out[6] = (uint8_t)((off >> 16) & 0xffu);
		out[7] = (uint8_t)((off >> 24) & 0xffu);
	}
}

static void
coff_emit_sym(Buf *sb, int is_bigobj, const uint8_t name8[8], uint32_t val,
	int32_t sec_num, uint16_t type, uint8_t scl, uint8_t naux)
{
	buf_put(sb, name8, 8);
	buf_put_u32(sb, val);
	if (is_bigobj)
		buf_put_u32(sb, (uint32_t)sec_num);
	else
		buf_put_u16(sb, (uint16_t)(int16_t)sec_num);
	buf_put_u16(sb, type);
	buf_put_u8(sb, scl);
	buf_put_u8(sb, naux);
}

static void
coff_emit_aux_sec(Buf *sb, int is_bigobj, uint32_t length, uint16_t nrel,
	uint32_t cksum, uint32_t assoc_sec_1based, uint8_t sel)
{
	buf_put_u32(sb, length);
	buf_put_u16(sb, nrel);
	buf_put_u16(sb, 0); /* NumberOfLinenumbers */
	buf_put_u32(sb, cksum);
	buf_put_u16(sb, (uint16_t)(assoc_sec_1based & 0xffffu));
	buf_put_u8(sb, sel);
	buf_put_u8(sb, 0); /* bReserved */
	buf_put_u16(sb, is_bigobj ? (uint16_t)((assoc_sec_1based >> 16) & 0xffffu) : 0u);
	if (is_bigobj)
		buf_put_u16(sb, 0); /* pad aux record from 18 to 20 bytes */
}

void
amd64_coff_finish(FILE *outf)
{
	iterstash(emit_stash_cb, 0);

	/* Ensure at least one section exists even for empty translation units */
	if (E0.nsecs == 0)
		coff_add_sec(".text", IMAGE_SCN_CNT_CODE | IMAGE_SCN_MEM_EXECUTE | IMAGE_SCN_MEM_READ, 16, 0);

	/* Under --seh, emit COFF .llvm_addrsig so lld-link /OPT:SAFEICF only folds
	 * functions not referenced by address (matching ELF SHT_LLVM_ADDRSIG). */
	int addrsig_sec_idx = -1;
	if (win_seh)
		addrsig_sec_idx = coff_add_sec(".llvm_addrsig", IMAGE_SCN_LNK_REMOVE, 1, 0);

	uint32_t n_active = (uint32_t)E0.nsecs;
	for (size_t i = 0; i < E0.nsecs; i++)
		E0.secs[i].out_shndx = (uint32_t)(i + 1);

	int is_bigobj = (n_active > COFF_MAX_STD_SECTIONS);

	/* String table begins with 4-byte total byte length (patched below) */
	Buf strtab = { 0 };
	buf_put_u32(&strtab, 4);

	uint8_t (*sec_names)[8] = emalloc(E0.nsecs * sizeof *sec_names);
	for (size_t i = 0; i < E0.nsecs; i++)
		coff_encode_name8(E0.secs[i].name, sec_names[i], &strtab, 1);

	uint32_t *sym_to_coff = emalloc((E0.nsyms ? E0.nsyms : 1) * sizeof *sym_to_coff);
	for (size_t i = 0; i < E0.nsyms; i++)
		sym_to_coff[i] = UINT32_MAX;

	Buf sym_buf = { 0 };
	uint32_t n_coff_syms = 0;
	uint32_t lit_seq = 0;
	size_t addrsig_aux_off = 0;

	/* Step A: section symbol + aux for every section, with primary COMDAT symbol right after */
	for (size_t i = 0; i < E0.nsecs; i++) {
		Sec *s = &E0.secs[i];
		uint8_t sname8[8];
		coff_encode_name8(s->name, sname8, &strtab, 0);

		s->coff_sec_sym_out = n_coff_syms;
		coff_emit_sym(&sym_buf, is_bigobj, sname8, 0, (int32_t)s->out_shndx, 0,
			IMAGE_SYM_CLASS_STATIC, 1);
		n_coff_syms++;

		int is_primary_comdat = (s->coff_comdat_sel == IMAGE_COMDAT_SELECT_NODUPLICATES ||
			s->coff_comdat_sel == IMAGE_COMDAT_SELECT_ANY);
		uint32_t aux_num = 0;
		if (s->coff_comdat_sel == IMAGE_COMDAT_SELECT_ASSOCIATIVE)
			aux_num = E0.secs[s->coff_assoc_sec].out_shndx;
		else if (is_primary_comdat)
			aux_num = s->out_shndx;
		uint16_t aux_nrel = s->nrelocs >= 0xffffu ? 0xffffu : (uint16_t)s->nrelocs;
		if ((int)i == addrsig_sec_idx)
			addrsig_aux_off = sym_buf.len;
		coff_emit_aux_sec(&sym_buf, is_bigobj, (uint32_t)sec_size(s), aux_nrel, 0,
			aux_num, s->coff_comdat_sel);
		n_coff_syms++;

		if (is_primary_comdat && s->coff_comdat_sym >= 0) {
			uint32_t si = (uint32_t)s->coff_comdat_sym;
			SymEnt *e = &E0.syms[si];
			uint8_t name8[8];
			const char *cname = e->name;
			char lbuf[16];
			if (!sym_is_global(e) && e->st_type == STT_OBJECT && is_literal_label(e->name)) {
				snprintf(lbuf, sizeof lbuf, ".L%u", lit_seq++);
				cname = lbuf;
			}
			coff_encode_name8(cname, name8, &strtab, 0);
			sym_to_coff[si] = n_coff_syms;
			coff_emit_sym(&sym_buf, is_bigobj, name8, (uint32_t)e->offset, (int32_t)s->out_shndx,
				e->st_type == STT_FUNC ? IMAGE_SYM_DTYPE_FUNCTION : 0u,
				sym_is_global(e) ? IMAGE_SYM_CLASS_EXTERNAL : IMAGE_SYM_CLASS_STATIC, 0);
			n_coff_syms++;
		}
	}

	/* Step B: all remaining defined, common, and undefined external symbols */
	for (size_t i = 0; i < E0.nsyms; i++) {
		if (sym_to_coff[i] != UINT32_MAX)
			continue;
		SymEnt *e = &E0.syms[i];
		uint8_t name8[8];
		const char *cname = e->name;
		char lbuf[16];
		if (e->defined && !sym_is_global(e) && e->st_type == STT_OBJECT && is_literal_label(e->name)) {
			snprintf(lbuf, sizeof lbuf, ".L%u", lit_seq++);
			cname = lbuf;
		}
		coff_encode_name8(cname, name8, &strtab, 0);
		sym_to_coff[i] = n_coff_syms;
		if (e->defined) {
			Sec *s = &E0.secs[e->sec_idx];
			coff_emit_sym(&sym_buf, is_bigobj, name8, (uint32_t)e->offset, (int32_t)s->out_shndx,
				e->st_type == STT_FUNC ? IMAGE_SYM_DTYPE_FUNCTION : 0u,
				sym_is_global(e) ? IMAGE_SYM_CLASS_EXTERNAL : IMAGE_SYM_CLASS_STATIC, 0);
		} else if (e->is_common) {
			coff_emit_sym(&sym_buf, is_bigobj, name8, (uint32_t)e->size, 0,
				0, IMAGE_SYM_CLASS_EXTERNAL, 0);
		} else {
			coff_emit_sym(&sym_buf, is_bigobj, name8, 0, 0,
				0, IMAGE_SYM_CLASS_EXTERNAL, 0);
		}
		n_coff_syms++;
	}

	/* Populate .llvm_addrsig with ULEB128 COFF symbol indices of every symbol
	 * defined in a non-executable section, common, or referenced by a
	 * relocation other than a direct call. */
	if (addrsig_sec_idx >= 0) {
		Sec *as = &E0.secs[addrsig_sec_idx];
		uint8_t *sig = calloc(E0.nsyms ? E0.nsyms : 1, 1);
		if (!sig)
			die("coff: out of memory");
		for (size_t i = 0; i < E0.nsecs; i++) {
			Sec *s = &E0.secs[i];
			for (size_t r = 0; r < s->nrelocs; r++) {
				Reloc *rel = &s->relocs[r];
				if (!rel->is_sec_rel && !rel->is_direct_call)
					sig[rel->sym_idx] = 1;
			}
		}
		for (size_t i = 0; i < E0.nsyms; i++) {
			SymEnt *e = &E0.syms[i];
			if (e->defined) {
				if (!(E0.secs[e->sec_idx].coff_flags & IMAGE_SCN_MEM_EXECUTE))
					sig[i] = 1;
			} else if (e->is_common) {
				sig[i] = 1;
			}
			if (!sig[i])
				continue;
			uint32_t v = sym_to_coff[i];
			do {
				uint8_t c = (uint8_t)(v & 0x7fu);
				v >>= 7;
				buf_put_u8(&as->buf, v ? (uint8_t)(c | 0x80u) : c);
			} while (v);
		}
		free(sig);
		patch_u32(sym_buf.data + addrsig_aux_off, (uint32_t)as->buf.len);
	}

	/* Patch 4-byte string table length */
	patch_u32(strtab.data, (uint32_t)strtab.len);

	/* Compute file layout */
	uint64_t hdr_size = is_bigobj ? 56ULL : 20ULL;
	uint64_t file_pos = hdr_size + (uint64_t)n_active * 40ULL;

	for (size_t i = 0; i < E0.nsecs; i++) {
		Sec *s = &E0.secs[i];
		if (!s->is_nobits && s->buf.len > 0) {
			file_pos = align_up(file_pos, 4);
			s->fileoff = file_pos;
			file_pos += s->buf.len;
		} else {
			s->fileoff = 0;
		}
		if (s->nrelocs > 0) {
			file_pos = align_up(file_pos, 4);
			s->rela_fileoff = file_pos;
			size_t n_emit = s->nrelocs + (s->nrelocs >= 0xffffu ? 1u : 0u);
			file_pos += (uint64_t)n_emit * 10ULL;
		} else {
			s->rela_fileoff = 0;
		}
	}
	file_pos = align_up(file_pos, 4);
	uint32_t ptr_sym = (uint32_t)file_pos;
	if (file_pos + sym_buf.len + strtab.len > 0xffffffffULL)
		die("coff: object file exceeds 4GB COFF offset limit");

	Buf out = { 0 };
	buf_reserve(&out, (size_t)(file_pos + sym_buf.len + strtab.len));

	/* Write COFF or BIGOBJ header */
	if (is_bigobj) {
		static const uint8_t bigobj_clsid[16] = {
			0xc7, 0xa1, 0xba, 0xd1, 0xee, 0xba, 0xa9, 0x4b,
			0xaf, 0x20, 0xfa, 0xf6, 0x6a, 0xa4, 0xdc, 0xb8
		};
		buf_put_u16(&out, 0u);
		buf_put_u16(&out, 0xffffu);
		buf_put_u16(&out, 2u);
		buf_put_u16(&out, IMAGE_FILE_MACHINE_AMD64);
		buf_put_u32(&out, 0u);
		buf_put(&out, bigobj_clsid, 16);
		buf_put_u32(&out, 0u);
		buf_put_u32(&out, 0u);
		buf_put_u32(&out, 0u);
		buf_put_u32(&out, 0u);
		buf_put_u32(&out, n_active);
		buf_put_u32(&out, ptr_sym);
		buf_put_u32(&out, n_coff_syms);
	} else {
		buf_put_u16(&out, IMAGE_FILE_MACHINE_AMD64);
		buf_put_u16(&out, (uint16_t)n_active);
		buf_put_u32(&out, 0u);
		buf_put_u32(&out, ptr_sym);
		buf_put_u32(&out, n_coff_syms);
		buf_put_u16(&out, 0u);
		buf_put_u16(&out, 0u);
	}

	/* Write 40-byte IMAGE_SECTION_HEADER entries */
	for (size_t i = 0; i < E0.nsecs; i++) {
		Sec *s = &E0.secs[i];
		uint32_t alg = coff_log2_align(s->align);
		uint32_t ch = s->coff_flags | ((alg + 1u) << 20);
		uint16_t nrel_hdr = (uint16_t)s->nrelocs;
		if (s->nrelocs >= 0xffffu) {
			ch |= IMAGE_SCN_LNK_NRELOC_OVFL;
			nrel_hdr = 0xffffu;
		}
		buf_put(&out, sec_names[i], 8);
		buf_put_u32(&out, 0u);
		buf_put_u32(&out, 0u);
		buf_put_u32(&out, (uint32_t)sec_size(s));
		buf_put_u32(&out, (uint32_t)s->fileoff);
		buf_put_u32(&out, (uint32_t)s->rela_fileoff);
		buf_put_u32(&out, 0u);
		buf_put_u16(&out, nrel_hdr);
		buf_put_u16(&out, 0u);
		buf_put_u32(&out, ch);
	}

	/* Write section bodies and 10-byte IMAGE_RELOCATION tables */
	for (size_t i = 0; i < E0.nsecs; i++) {
		Sec *s = &E0.secs[i];
		if (!s->is_nobits && s->buf.len > 0) {
			if (out.len < s->fileoff)
				buf_put_zeros(&out, (size_t)(s->fileoff - out.len));
			buf_put(&out, s->buf.data, s->buf.len);
		}
		if (s->nrelocs > 0) {
			if (out.len < s->rela_fileoff)
				buf_put_zeros(&out, (size_t)(s->rela_fileoff - out.len));
			if (s->nrelocs >= 0xffffu) {
				buf_put_u32(&out, (uint32_t)(s->nrelocs + 1u));
				buf_put_u32(&out, 0u);
				buf_put_u16(&out, 0u);
			}
			for (size_t r = 0; r < s->nrelocs; r++) {
				Reloc *rel = &s->relocs[r];
				uint32_t snum = rel->is_sec_rel
					? E0.secs[rel->sym_idx].coff_sec_sym_out
					: sym_to_coff[rel->sym_idx];
				buf_put_u32(&out, (uint32_t)rel->offset);
				buf_put_u32(&out, snum);
				buf_put_u16(&out, (uint16_t)rel->type);
			}
		}
	}

	/* Write COFF symbol table and string table */
	if (out.len < ptr_sym)
		buf_put_zeros(&out, (size_t)(ptr_sym - out.len));
	buf_put(&out, sym_buf.data, sym_buf.len);
	buf_put(&out, strtab.data, strtab.len);

	if (fwrite(out.data, 1, out.len, outf) != out.len)
		die("coff: failed to write object file");

	free(out.data);
	free(sym_buf.data);
	free(strtab.data);
	free(sym_to_coff);
	free(sec_names);
	elf_free_state();
}
