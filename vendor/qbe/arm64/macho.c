#include "all.h"

/*
 * Direct 64-bit ARM64 object emitter:
 * - Mach-O (.o) for arm64_apple
 * - PE/COFF (.obj, incl. ARM64 .pdata/.xdata SEH and BIGOBJ >65,279 sections) for arm64_win
 * Self-contained binary format definitions (compiles cleanly on macOS, Linux, and Windows).
 */

/* ---- PE/COFF ARM64 constants ---- */

#define IMAGE_FILE_MACHINE_ARM64         0xaa64u
#define IMAGE_SCN_CNT_CODE               0x00000020u
#define IMAGE_SCN_CNT_INITIALIZED_DATA   0x00000040u
#define IMAGE_SCN_CNT_UNINITIALIZED_DATA 0x00000080u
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

#define IMAGE_REL_ARM64_ADDR32           1u
#define IMAGE_REL_ARM64_ADDR32NB         2u
#define IMAGE_REL_ARM64_BRANCH26         3u
#define IMAGE_REL_ARM64_PAGEBASE_REL21   4u
#define IMAGE_REL_ARM64_PAGEOFFSET_12A   6u
#define IMAGE_REL_ARM64_PAGEOFFSET_12L   7u
#define IMAGE_REL_ARM64_ADDR64           14u

#define COFF_MAX_STD_SECTIONS            65279u

/* ---- Mach-O 64-bit constants & wire structures ---- */

#define MH_MAGIC_64            0xfeedfacfu
#define CPU_TYPE_ARM64         0x0100000cu
#define CPU_SUBTYPE_ARM64_ALL  0x00000000u
#define MH_OBJECT              0x00000001u
#define MH_SUBSECTIONS_VIA_SYMBOLS 0x00002000u

#define LC_SYMTAB              0x00000002u
#define LC_DYSYMTAB            0x0000000bu
#define LC_SEGMENT_64          0x00000019u
#define LC_BUILD_VERSION       0x00000032u

#define S_REGULAR                  0x00000000u
#define S_ZEROFILL                 0x00000001u
#define S_4BYTE_LITERALS           0x00000003u
#define S_8BYTE_LITERALS           0x00000004u
#define S_16BYTE_LITERALS          0x0000000eu
#define S_THREAD_LOCAL_REGULAR     0x00000011u
#define S_THREAD_LOCAL_VARIABLES   0x00000013u
#define S_ATTR_PURE_INSTRUCTIONS   0x80000000u
#define S_ATTR_SOME_INSTRUCTIONS   0x00000400u

#define N_UNDF 0x00u
#define N_EXT  0x01u
#define N_SECT 0x0eu
#define N_PEXT 0x10u
#define N_WEAK_DEF 0x0080u

#define ARM64_RELOC_UNSIGNED            0u
#define ARM64_RELOC_BRANCH26            2u
#define ARM64_RELOC_PAGE21              3u
#define ARM64_RELOC_PAGEOFF12           4u
#define ARM64_RELOC_GOT_LOAD_PAGE21     5u
#define ARM64_RELOC_GOT_LOAD_PAGEOFF12  6u
#define ARM64_RELOC_TLVP_LOAD_PAGE21    8u
#define ARM64_RELOC_TLVP_LOAD_PAGEOFF12 9u
#define ARM64_RELOC_ADDEND              10u

typedef struct {
	uint32_t magic;
	uint32_t cputype;
	uint32_t cpusubtype;
	uint32_t filetype;
	uint32_t ncmds;
	uint32_t sizeofcmds;
	uint32_t flags;
	uint32_t reserved;
} MachHeader64;

typedef struct {
	uint32_t cmd;
	uint32_t cmdsize;
	char segname[16];
	uint64_t vmaddr;
	uint64_t vmsize;
	uint64_t fileoff;
	uint64_t filesize;
	uint32_t maxprot;
	uint32_t initprot;
	uint32_t nsects;
	uint32_t flags;
} SegmentCmd64;

typedef struct {
	char sectname[16];
	char segname[16];
	uint64_t addr;
	uint64_t size;
	uint32_t offset;
	uint32_t align;
	uint32_t reloff;
	uint32_t nreloc;
	uint32_t flags;
	uint32_t reserved1;
	uint32_t reserved2;
	uint32_t reserved3;
} Section64;

typedef struct {
	uint32_t cmd;
	uint32_t cmdsize;
	uint32_t platform;
	uint32_t minos;
	uint32_t sdk;
	uint32_t ntools;
} BuildVerCmd;

typedef struct {
	uint32_t cmd;
	uint32_t cmdsize;
	uint32_t symoff;
	uint32_t nsyms;
	uint32_t stroff;
	uint32_t strsize;
} SymtabCmd;

typedef struct {
	uint32_t cmd;
	uint32_t cmdsize;
	uint32_t ilocalsym;
	uint32_t nlocalsym;
	uint32_t iextdefsym;
	uint32_t nextdefsym;
	uint32_t iundefsym;
	uint32_t nundefsym;
	uint32_t tocoff;
	uint32_t ntoc;
	uint32_t modtaboff;
	uint32_t nmodtab;
	uint32_t extrefsymoff;
	uint32_t nextrefsyms;
	uint32_t indirectsymoff;
	uint32_t nindirectsyms;
	uint32_t extreloff;
	uint32_t nextrel;
	uint32_t locreloff;
	uint32_t nlocrel;
} DysymtabCmd;

typedef struct {
	uint32_t n_strx;
	uint8_t n_type;
	uint8_t n_sect;
	uint16_t n_desc;
	uint64_t n_value;
} Nlist64;

typedef struct {
	int32_t r_address;
	uint32_t r_info;
} RelocInfo;

static inline uint32_t
pack_reloc_info(uint32_t symnum, uint32_t pcrel, uint32_t len, uint32_t ext, uint32_t type)
{
	return (symnum & 0x00ffffffu)
		| ((pcrel & 1u) << 24)
		| ((len & 3u) << 25)
		| ((ext & 1u) << 27)
		| ((type & 0xfu) << 28);
}

/* ---- ELF64 AArch64 constants & wire structures (self-contained) ---- */

#define ELF64_EI_NIDENT   16
#define ELF64_CLASS64     2
#define ELF64_DATA2LSB    1
#define ELF64_EV_CURRENT  1
#define ELF64_OSABI_NONE  0

#define ELF64_ET_REL      1
#define ELF64_EM_AARCH64  183

#define ELF64_SHT_NULL         0u
#define ELF64_SHT_PROGBITS     1u
#define ELF64_SHT_SYMTAB       2u
#define ELF64_SHT_STRTAB       3u
#define ELF64_SHT_RELA         4u
#define ELF64_SHT_NOBITS       8u
#define ELF64_SHT_SYMTAB_SHNDX 18u
#define ELF64_SHT_LLVM_ADDRSIG 0x6fff4c03u

#define ELF64_SHF_WRITE     0x1ULL
#define ELF64_SHF_ALLOC     0x2ULL
#define ELF64_SHF_EXECINSTR 0x4ULL
#define ELF64_SHF_INFO_LINK 0x40ULL
#define ELF64_SHF_TLS       0x400ULL
#define ELF64_SHF_EXCLUDE   0x80000000ULL

#define ELF64_SHN_UNDEF     0u
#define ELF64_SHN_LORESERVE 0xff00u
#define ELF64_SHN_ABS       0xfff1u
#define ELF64_SHN_COMMON    0xfff2u
#define ELF64_SHN_XINDEX    0xffffu

#define ELF64_STB_LOCAL   0u
#define ELF64_STB_GLOBAL  1u
#define ELF64_STB_WEAK    2u

#define ELF64_STT_NOTYPE  0u
#define ELF64_STT_OBJECT  1u
#define ELF64_STT_FUNC    2u
#define ELF64_STT_SECTION 3u
#define ELF64_STT_FILE    4u
#define ELF64_STT_TLS     6u

#define ELF64_STV_HIDDEN  2u

#define ELF64_ST_INFO(b, t) ((uint8_t)(((b) << 4) | ((t) & 0xfu)))
#define ELF64_R_INFO(s, t)  ((((uint64_t)(s)) << 32) | ((uint64_t)(t) & 0xffffffffULL))

#define R_AARCH64_ABS64                    257u
#define R_AARCH64_ABS32                    258u
#define R_AARCH64_ADR_PREL_PG_HI21         275u
#define R_AARCH64_ADD_ABS_LO12_NC          277u
#define R_AARCH64_LDST8_ABS_LO12_NC        278u
#define R_AARCH64_LDST16_ABS_LO12_NC       284u
#define R_AARCH64_LDST32_ABS_LO12_NC       285u
#define R_AARCH64_LDST64_ABS_LO12_NC       286u
#define R_AARCH64_JUMP26                   282u
#define R_AARCH64_CALL26                   283u
#define R_AARCH64_ADR_GOT_PAGE             311u
#define R_AARCH64_LD64_GOT_LO12_NC         312u
#define R_AARCH64_TLSLE_ADD_TPREL_HI12     549u
#define R_AARCH64_TLSLE_ADD_TPREL_LO12_NC  551u

typedef struct {
	uint8_t  e_ident[ELF64_EI_NIDENT];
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
} A64Elf64_Ehdr;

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
} A64Elf64_Shdr;

typedef struct {
	uint32_t st_name;
	uint8_t  st_info;
	uint8_t  st_other;
	uint16_t st_shndx;
	uint64_t st_value;
	uint64_t st_size;
} A64Elf64_Sym;

typedef struct {
	uint64_t r_offset;
	uint64_t r_info;
	int64_t  r_addend;
} A64Elf64_Rela;

MAKESURE(a64_elf64_ehdr_size, sizeof(A64Elf64_Ehdr) == 64);
MAKESURE(a64_elf64_shdr_size, sizeof(A64Elf64_Shdr) == 64);
MAKESURE(a64_elf64_sym_size,  sizeof(A64Elf64_Sym)  == 24);
MAKESURE(a64_elf64_rela_size, sizeof(A64Elf64_Rela) == 24);

/* ---- Dynamic buffers, sections, symbols ---- */

enum {
	OBJ_MACHO = 0,
	OBJ_COFF  = 1,
	OBJ_ELF   = 2,
};

typedef struct {
	uint8_t *data;
	size_t len;
	size_t cap;
} Buf;

typedef struct {
	int32_t offset;
	uint32_t sym_idx;   /* symbol table index (or 24-bit signed addend if type==ADDEND) */
	uint8_t pcrel;
	uint8_t length;
	uint8_t is_extern;
	uint32_t type;
	int64_t addend;     /* ELF64 SHT_RELA explicit addend */
} Reloc;

typedef struct {
	uint32_t offset;
	uint8_t  is_data; /* 0 = "$x", 1 = "$d" */
} ElfMapSym;

typedef struct {
	char segname[16];
	char sectname[16];
	uint32_t flags;
	uint32_t align_log2;
	int is_zerofill;
	Buf buf;
	uint64_t zf_size;
	Reloc *relocs;
	size_t nrelocs;
	size_t cap_relocs;
	/* Layout fields filled in finish() */
	int out_sect_num; /* 1-based section index, 0 if skipped */
	uint64_t vmaddr;
	uint32_t fileoff;
	uint32_t reloff;
	/* COFF-only fields (zeroed in Mach-O / ELF) */
	uint8_t coff_comdat_sel;   /* 0 = regular, 1 = NODUPLICATES, 5 = ASSOCIATIVE */
	int coff_assoc_sec;        /* 0-based parent M.secs index when sel == 5 */
	int coff_comdat_sym;       /* M.syms index of COMDAT symbol when sel == 1, else -1 */
	uint32_t coff_sec_sym_out; /* output COFF symbol index of this section's STATIC symbol */
	char *coff_name;           /* full COFF (>16 chars) or ELF section name (NULL -> sectname) */
	/* ELF-only fields (zeroed in Mach-O / COFF) */
	uint32_t elf_sh_type;
	uint64_t elf_sh_flags;
	int elf_has_sym;
	int private_literal;
	uint32_t elf_sh_name_off;
	uint32_t elf_rela_sh_name_off;
	uint64_t elf_fileoff;
	uint64_t elf_rela_fileoff;
	ElfMapSym *elf_maps;
	size_t n_elf_maps;
	size_t cap_elf_maps;
} Sec;

typedef struct {
	char *name;
	uint32_t hash;
	int defined;
	int is_export;
	int is_weak;
	int is_common;
	int is_fn;
	int keep_name;
	uint8_t elf_type;      /* ELF64 STT_* */
	int sec_idx;
	uint64_t offset;       /* offset in section, size (Mach-O/COFF common), or align (ELF common) */
	uint64_t size;         /* ELF64 st_size */
	uint32_t common_align; /* log2 alignment if common */
} SymEnt;

static int
a64_sym_is_global(const SymEnt *e)
{
	return e->is_export || e->is_weak;
}

typedef struct {
	uint32_t pc_off;
	uint32_t target_bid;
	uint32_t base;
	uint32_t src_bid; /* the block a tbz / tbnz ends */
	uint8_t imm;      /* width of the offset field: 26, 19 or 14 */
} BrFixup;

typedef struct {
	uint32_t entry_off;
	uint32_t tbl_base_off;
	uint32_t target_bid;
} JtblFixup;

typedef struct {
	uint32_t pc_off;
	uint32_t owner_bid;
} AdrFixup;

enum {
	SEC_TEXT = 0,
	SEC_CONST,
	SEC_LIT4,
	SEC_LIT8,
	SEC_LIT16,
	SEC_DATA,
	SEC_BSS,
	SEC_TLVVARS,
	SEC_TLVDATA,
	SEC_BUILTIN_COUNT
};

typedef struct {
	uint32_t macho_platform;
	uint32_t minos_ver;
	int layout_only;
	int obj_fmt;          /* OBJ_MACHO, OBJ_COFF, OBJ_ELF */
	int cur_text_sec;     /* SEC_TEXT for Mach-O; per-fn section for COFF / ELF */
	int coff_rdata_sec;   /* shared non-COMDAT .rdata (FP literals / quoted syms) */
	int coff_data_sec;    /* shared non-COMDAT .data (quoted syms) */
	int coff_bss_sec;     /* shared non-COMDAT .bss (quoted syms) */
	int elf_text_sec;     /* shared .text (quoted fns / empty file fallback) */
	int elf_rodata_sec;   /* shared .rodata (FP literals / quoted rodata) */
	int elf_data_sec;     /* shared .data (quoted data) */
	int elf_bss_sec;      /* shared .bss (quoted bss) */
	int elf_tdata_sec;    /* .tdata (initialized TLS) */
	int elf_tbss_sec;     /* .tbss (zero-initialized TLS) */
	Sec *secs;
	size_t nsecs;
	size_t cap_secs;

	SymEnt *syms;
	size_t nsyms;
	size_t cap_syms;

	/* Open-addressed hash table for symbol lookup: slot stores sym_idx + 1 (0 = empty) */
	uint32_t *sym_ht;
	size_t sym_ht_cap;

	/* Current data definition state */
	char *dat_name;
	Lnk dat_lnk;
	char *dat_sec_str;
	char *dat_secf_str;
	int dat_sec_idx;
	int64_t dat_zero;
	int dat_sym_idx;
	uint64_t dat_sym_start;
} MachO;

static MachO M;

static void
buf_reserve_slow(Buf *b, size_t extra)
{
	if (extra > SIZE_MAX - b->len)
		die("out of memory");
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
		die("out of memory");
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

static void
buf_put_u8(Buf *b, uint8_t v)
{
	buf_reserve(b, 1);
	b->data[b->len++] = v;
}

static void
buf_put_u16(Buf *b, uint16_t v)
{
	uint8_t t[2];
	t[0] = (uint8_t)(v & 0xffu);
	t[1] = (uint8_t)((v >> 8) & 0xffu);
	buf_put(b, t, 2);
}

static void
buf_put_u32(Buf *b, uint32_t v)
{
	uint8_t t[4];
	t[0] = (uint8_t)(v & 0xffu);
	t[1] = (uint8_t)((v >> 8) & 0xffu);
	t[2] = (uint8_t)((v >> 16) & 0xffu);
	t[3] = (uint8_t)((v >> 24) & 0xffu);
	buf_put(b, t, 4);
}

static void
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

static uint32_t
log2_align(uint32_t a)
{
	uint32_t lg = 0;
	if (a <= 1)
		return 0;
	while ((1u << lg) < a && lg < 16)
		lg++;
	return lg;
}

static uint64_t
align_up(uint64_t v, uint64_t a)
{
	if (a <= 1)
		return v;
	return (v + a - 1) & ~(a - 1);
}

static int
add_sec(const char *seg, const char *sect, uint32_t flags, uint32_t align_log2, int is_zf)
{
	if (M.nsecs == M.cap_secs) {
		M.cap_secs = M.cap_secs ? M.cap_secs * 2 : 16;
		M.secs = realloc(M.secs, M.cap_secs * sizeof *M.secs);
		if (!M.secs)
			die("out of memory");
	}
	Sec *s = &M.secs[M.nsecs];
	memset(s, 0, sizeof *s);
	strncpy(s->segname, seg, 16);
	strncpy(s->sectname, sect, 16);
	s->flags = flags;
	s->align_log2 = align_log2;
	s->is_zerofill = is_zf;
	s->coff_comdat_sym = -1;
	s->coff_assoc_sec = -1;
	return (int)(M.nsecs++);
}

static uint64_t
sec_size(const Sec *s)
{
	return s->is_zerofill ? s->zf_size : (uint64_t)s->buf.len;
}

static void
sec_align(int sec_idx, uint32_t align_bytes)
{
	Sec *s = &M.secs[sec_idx];
	uint32_t lg = log2_align(align_bytes);
	if (lg > s->align_log2)
		s->align_log2 = lg;
	uint64_t a = 1ULL << lg;
	uint64_t cur = sec_size(s);
	uint64_t nxt = align_up(cur, a);
	if (nxt > cur) {
		if (s->is_zerofill)
			s->zf_size = nxt;
		else
			buf_put_zeros(&s->buf, (size_t)(nxt - cur));
	}
}

static void
sec_add_reloc_ex(int sec_idx, int32_t offset, uint32_t sym_idx, uint8_t pcrel, uint8_t len, uint8_t is_ext, uint32_t type, int64_t addend)
{
	Sec *s = &M.secs[sec_idx];
	if (s->nrelocs == s->cap_relocs) {
		s->cap_relocs = s->cap_relocs ? s->cap_relocs * 2 : 64;
		s->relocs = realloc(s->relocs, s->cap_relocs * sizeof *s->relocs);
		if (!s->relocs)
			die("out of memory");
	}
	Reloc *r = &s->relocs[s->nrelocs++];
	/* Only S + A relocations stay exact when `ld -r` moves a literal away
	 * from offset 0 of a merged section; GOT, PLT and TLS forms resolve the
	 * symbol itself and keep its name. */
	if (M.obj_fmt == OBJ_ELF && type != R_AARCH64_ABS64 && type != R_AARCH64_ABS32 &&
	    type != R_AARCH64_ADR_PREL_PG_HI21 && type != R_AARCH64_ADD_ABS_LO12_NC &&
	    type != R_AARCH64_LDST8_ABS_LO12_NC && type != R_AARCH64_LDST16_ABS_LO12_NC &&
	    type != R_AARCH64_LDST32_ABS_LO12_NC && type != R_AARCH64_LDST64_ABS_LO12_NC)
		M.syms[sym_idx].keep_name = 1;
	r->offset = offset;
	r->sym_idx = sym_idx;
	r->pcrel = pcrel;
	r->length = len;
	r->is_extern = is_ext;
	r->type = type;
	r->addend = addend;
}

static void
sec_add_reloc(int sec_idx, int32_t offset, uint32_t sym_idx, uint8_t pcrel, uint8_t len, uint8_t is_ext, uint32_t type)
{
	sec_add_reloc_ex(sec_idx, offset, sym_idx, pcrel, len, is_ext, type, 0);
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
		die("out of memory");
	size_t mask = ncap - 1;
	for (size_t i = 0; i < M.nsyms; i++) {
		size_t slot = M.syms[i].hash & mask;
		while (nt[slot] != 0)
			slot = (slot + 1) & mask;
		nt[slot] = (uint32_t)(i + 1);
	}
	free(M.sym_ht);
	M.sym_ht = nt;
	M.sym_ht_cap = ncap;
}

static uint32_t
sym_intern(const char *name)
{
	if (M.sym_ht_cap == 0)
		sym_ht_rehash(4096);
	else if ((M.nsyms + 1) * 2 > M.sym_ht_cap)
		sym_ht_rehash(M.sym_ht_cap * 2);

	size_t mask = M.sym_ht_cap - 1;
	uint32_t h = fnv1a(name);
	size_t slot = h & mask;
	while (M.sym_ht[slot] != 0) {
		uint32_t idx = M.sym_ht[slot] - 1;
		if (M.syms[idx].hash == h && strcmp(M.syms[idx].name, name) == 0)
			return idx;
		slot = (slot + 1) & mask;
	}

	if (M.nsyms == M.cap_syms) {
		M.cap_syms = M.cap_syms ? M.cap_syms * 2 : 1024;
		M.syms = realloc(M.syms, M.cap_syms * sizeof *M.syms);
		if (!M.syms)
			die("out of memory");
	}
	uint32_t idx = (uint32_t)M.nsyms++;
	SymEnt *e = &M.syms[idx];
	memset(e, 0, sizeof *e);
	size_t nlen = strlen(name) + 1;
	e->name = emalloc(nlen);
	memcpy(e->name, name, nlen);
	e->hash = h;
	e->sec_idx = -1;
	M.sym_ht[slot] = idx + 1;
	return idx;
}

/* Compiler-generated, unnamed string literals in the source language. */
static int
a64_is_literal_label(const char *name)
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

/* A local of a Pion unit that pionc split into QBE chunks, exported only so
 * the unit's other chunks can reach it (`pion_pkg_u<8 hex>_<name>`, pionc's
 * `drv_chunk_prefix`): private extern, so the static link still resolves it
 * but keeps it out of the executable's export trie. */
static int
a64_is_unit_chunk_sym(const char *n)
{
	if (n[0] == '_')
		n++;
	if (strncmp(n, "pion_pkg_u", 10) != 0)
		return 0;
	for (int i = 10; i < 18; i++)
		if (!((n[i] >= '0' && n[i] <= '9') || (n[i] >= 'a' && n[i] <= 'f')))
			return 0;
	return n[18] == '_';
}

static char *
format_macho_sym(const char *raw, const char *sfx, char *buf, size_t bufsz)
{
	size_t len = strlen(raw);
	size_t slen = strlen(sfx);
	if (len >= 2 && raw[0] == '"' && raw[len - 1] == '"') {
		size_t inner = len - 2;
		if (inner + slen + 1 > bufsz)
			die("symbol name too long: %s", raw);
		memcpy(buf, raw + 1, inner);
		memcpy(buf + inner, sfx, slen);
		buf[inner + slen] = '\0';
	} else {
		size_t plen = strlen(T.assym);
		if (plen + len + slen + 1 > bufsz)
			die("symbol name too long: %s", raw);
		memcpy(buf, T.assym, plen);
		memcpy(buf + plen, raw, len);
		memcpy(buf + plen + len, sfx, slen);
		buf[plen + len + slen] = '\0';
	}
	return buf;
}

static uint32_t
sym_ref_qbe(const char *raw, const char *sfx)
{
	char buf[1024];
	return sym_intern(format_macho_sym(raw, sfx, buf, sizeof buf));
}

static uint32_t
sym_define(const char *raw, const char *sfx, int sec_idx, uint64_t offset, int is_export)
{
	uint32_t idx = sym_ref_qbe(raw, sfx);
	SymEnt *e = &M.syms[idx];
	e->defined = 1;
	e->is_common = 0;
	e->sec_idx = sec_idx;
	e->offset = offset;
	if (is_export)
		e->is_export = 1;
	return idx;
}

/* ---- ARM64 instruction encoding ---- */

enum {
	V31 = 0x1fffffff,
};

static inline uint32_t
greg(int r)
{
	if (r == SP)
		return 31u;
	if (R0 <= r && r <= LR)
		return (uint32_t)(r - R0);
	die("macho: invalid gpr %d", r);
}

static inline uint32_t
freg(int r)
{
	if (r == V31)
		return 31u;
	if (V0 <= r && r <= V30)
		return (uint32_t)(r - V0);
	die("macho: invalid fpr %d", r);
}

static inline void
emit_u32(uint32_t insn)
{
	buf_put_u32(&M.secs[M.cur_text_sec].buf, insn);
}

static inline uint32_t
text_pos(void)
{
	return (uint32_t)M.secs[M.cur_text_sec].buf.len;
}

/* ARM64 condition codes */
enum {
	CC_EQ = 0x0, CC_NE = 0x1,
	CC_CS = 0x2, CC_CC = 0x3,
	CC_MI = 0x4, CC_PL = 0x5,
	CC_VS = 0x6, CC_VC = 0x7,
	CC_HI = 0x8, CC_LS = 0x9,
	CC_GE = 0xa, CC_LT = 0xb,
	CC_GT = 0xc, CC_LE = 0xd,
};

static const uint8_t cmp_cc[NCmp][2] = {
	[Cieq]       = { CC_EQ, CC_NE },
	[Cine]       = { CC_NE, CC_EQ },
	[Cisge]      = { CC_GE, CC_LT },
	[Cisgt]      = { CC_GT, CC_LE },
	[Cisle]      = { CC_LE, CC_GT },
	[Cislt]      = { CC_LT, CC_GE },
	[Ciuge]      = { CC_CS, CC_CC },
	[Ciugt]      = { CC_HI, CC_LS },
	[Ciule]      = { CC_LS, CC_HI },
	[Ciult]      = { CC_CC, CC_CS },
	[NCmpI+Cfeq] = { CC_EQ, CC_NE },
	[NCmpI+Cfge] = { CC_GE, CC_LT },
	[NCmpI+Cfgt] = { CC_GT, CC_LE },
	[NCmpI+Cfle] = { CC_LS, CC_HI },
	[NCmpI+Cflt] = { CC_MI, CC_PL },
	[NCmpI+Cfne] = { CC_NE, CC_EQ },
	[NCmpI+Cfo]  = { CC_VC, CC_VS },
	[NCmpI+Cfuo] = { CC_VS, CC_VC },
};

static int
encode_logimm(uint64_t v, int is64, uint32_t *out_n, uint32_t *out_immr, uint32_t *out_imms)
{
	uint64_t val = is64 ? v : (v & 0xffffffffULL);
	int max_esize = is64 ? 64 : 32;
	if (val == 0 || (is64 ? val == ~0ULL : val == 0xffffffffULL))
		return 0;

	int esize = max_esize;
	for (int s = 2; s < max_esize; s <<= 1) {
		uint64_t mask = (1ULL << s) - 1;
		uint64_t pat = val & mask;
		uint64_t rep = 0;
		for (int pos = 0; pos < max_esize; pos += s)
			rep |= pat << pos;
		if (rep == val) {
			esize = s;
			break;
		}
	}

	uint64_t emask = (esize == 64) ? ~0ULL : ((1ULL << esize) - 1);
	uint64_t elem = val & emask;
	int rot = 0;
	while (rot < esize) {
		if ((elem & 1ULL) && !(elem & (1ULL << (esize - 1))))
			break;
		elem = ((elem >> 1) | ((elem & 1ULL) << (esize - 1))) & emask;
		rot++;
	}

	int ones = 0;
	uint64_t tmp = elem;
	while (tmp & 1ULL) {
		ones++;
		tmp >>= 1;
	}
	if (tmp != 0 || ones == 0 || ones == esize)
		return 0;

	uint32_t immr = (uint32_t)((esize - rot) % esize);
	uint32_t N = (esize == 64) ? 1u : 0u;
	uint32_t imms = (esize == 64)
		? (uint32_t)(ones - 1)
		: (uint32_t)(((~(uint32_t)(esize * 2 - 1)) & 0x3fu) | (uint32_t)(ones - 1));

	*out_n = N;
	*out_immr = immr;
	*out_imms = imms;
	return 1;
}

static uint32_t
encode_fp8(Con *c, int k)
{
	uint32_t sign, exp, frac, bbit;
	if (k == Kd) {
		uint64_t b = (uint64_t)c->bits.i;
		sign = (uint32_t)((b >> 63) & 1u);
		exp = (uint32_t)((b >> 52) & 0x7ffu);
		frac = (uint32_t)((b >> 48) & 0xfu);
		bbit = ((exp >> 10) & 1u) ^ 1u;
	} else {
		uint32_t b = (uint32_t)c->bits.i;
		sign = (b >> 31) & 1u;
		exp = (b >> 23) & 0xffu;
		frac = (b >> 19) & 0xfu;
		bbit = ((exp >> 7) & 1u) ^ 1u;
	}
	return (sign << 7) | (bbit << 6) | ((exp & 3u) << 4) | frac;
}

/* Instruction helpers */
static void enc_add_imm(int is64, uint32_t rd, uint32_t rn, uint64_t imm)
{
	uint32_t sf = is64 ? 1u : 0u;
	uint32_t sh = 0, imm12;
	if (imm & 0xfff000ULL) {
		assert(!(imm & ~0xfff000ULL));
		sh = 1;
		imm12 = (uint32_t)(imm >> 12);
	} else {
		assert(!(imm & ~0xfffULL));
		imm12 = (uint32_t)imm;
	}
	emit_u32(0x11000000u | (sf << 31) | (sh << 22) | (imm12 << 10) | (rn << 5) | rd);
}

static void enc_sub_imm(int is64, uint32_t rd, uint32_t rn, uint64_t imm)
{
	uint32_t sf = is64 ? 1u : 0u;
	uint32_t sh = 0, imm12;
	if (imm & 0xfff000ULL) {
		assert(!(imm & ~0xfff000ULL));
		sh = 1;
		imm12 = (uint32_t)(imm >> 12);
	} else {
		assert(!(imm & ~0xfffULL));
		imm12 = (uint32_t)imm;
	}
	emit_u32(0x51000000u | (sf << 31) | (sh << 22) | (imm12 << 10) | (rn << 5) | rd);
}

static void enc_add_reg(int is64, int rd_r, int rn_r, int rm_r)
{
	uint32_t sf = is64 ? 1u : 0u;
	uint32_t rd = greg(rd_r), rn = greg(rn_r), rm = greg(rm_r);
	if (rd_r == SP || rn_r == SP) {
		/* ADD (extended register) UXTX #0 */
		emit_u32(0x0b206000u | (sf << 31) | (rm << 16) | (rn << 5) | rd);
	} else {
		emit_u32(0x0b000000u | (sf << 31) | (rm << 16) | (rn << 5) | rd);
	}
}

static void enc_sub_reg(int is64, int rd_r, int rn_r, int rm_r)
{
	uint32_t sf = is64 ? 1u : 0u;
	uint32_t rd = greg(rd_r), rn = greg(rn_r), rm = greg(rm_r);
	if (rd_r == SP || rn_r == SP) {
		/* SUB (extended register) UXTX #0 */
		emit_u32(0x4b206000u | (sf << 31) | (rm << 16) | (rn << 5) | rd);
	} else {
		emit_u32(0x4b000000u | (sf << 31) | (rm << 16) | (rn << 5) | rd);
	}
}

static void enc_mov_reg(int is64, int rd_r, int rn_r)
{
	uint32_t rd = greg(rd_r), rn = greg(rn_r);
	if (rd_r == SP || rn_r == SP) {
		assert(is64);
		emit_u32(0x91000000u | (rn << 5) | rd);
	} else {
		uint32_t sf = is64 ? 1u : 0u;
		emit_u32(0x2a0003e0u | (sf << 31) | (rn << 16) | rd);
	}
}

static void enc_movz(int is64, uint32_t rd, uint16_t imm16, uint32_t hw)
{
	uint32_t sf = is64 ? 1u : 0u;
	emit_u32(0x52800000u | (sf << 31) | (hw << 21) | ((uint32_t)imm16 << 5) | rd);
}

static void enc_movn(int is64, uint32_t rd, uint16_t imm16, uint32_t hw)
{
	uint32_t sf = is64 ? 1u : 0u;
	emit_u32(0x12800000u | (sf << 31) | (hw << 21) | ((uint32_t)imm16 << 5) | rd);
}

static void enc_movk(int is64, uint32_t rd, uint16_t imm16, uint32_t hw)
{
	uint32_t sf = is64 ? 1u : 0u;
	emit_u32(0x72800000u | (sf << 31) | (hw << 21) | ((uint32_t)imm16 << 5) | rd);
}

static void enc_stp_pre(uint32_t rt, uint32_t rt2, uint32_t rn, int64_t off)
{
	assert((off % 8) == 0 && off >= -512 && off <= 504);
	uint32_t imm7 = (uint32_t)((off / 8) & 0x7f);
	emit_u32(0xa9800000u | (imm7 << 15) | (rt2 << 10) | (rn << 5) | rt);
}

static void enc_ldp_post(uint32_t rt, uint32_t rt2, uint32_t rn, int64_t off)
{
	assert((off % 8) == 0 && off >= -512 && off <= 504);
	uint32_t imm7 = (uint32_t)((off / 8) & 0x7f);
	emit_u32(0xa8c00000u | (imm7 << 15) | (rt2 << 10) | (rn << 5) | rt);
}

/* ---- Function emission state ---- */

typedef struct {
	uint8_t bytes[4];
	uint8_t len;
} UnwOp;

typedef struct {
	Fn *fn;
	uint64_t frame;
	int frameless;
	uint padding;
	int far;
	BrFixup *fixups;
	size_t nfixups;
	size_t cap_fixups;
	JtblFixup *jtfixups;
	size_t njtfixups;
	size_t cap_jtfixups;
	AdrFixup *adrfixups;
	size_t nadrfixups;
	size_t cap_adrfixups;
	/* ARM64 Windows SEH unwind recording (used only when M.is_coff && win_seh) */
	UnwOp pro_ops[64];
	int n_pro_ops;
	UnwOp epi_ops[64];
	int n_epi_ops;
	int have_epi_ops;
	uint32_t *epi_starts;
	size_t n_epi_starts;
	size_t cap_epi_starts;
} ME;

static void
me_add_jtfixup(ME *e, uint32_t entry_off, uint32_t tbl_base_off, uint32_t target_bid)
{
	if (e->njtfixups == e->cap_jtfixups) {
		e->cap_jtfixups = e->cap_jtfixups ? e->cap_jtfixups * 2 : 64;
		e->jtfixups = realloc(e->jtfixups, e->cap_jtfixups * sizeof *e->jtfixups);
		if (!e->jtfixups)
			die("out of memory");
	}
	JtblFixup *f = &e->jtfixups[e->njtfixups++];
	f->entry_off = entry_off;
	f->tbl_base_off = tbl_base_off;
	f->target_bid = target_bid;
}

static void
me_add_adrfixup(ME *e, uint32_t pc_off, uint32_t owner_bid)
{
	if (e->nadrfixups == e->cap_adrfixups) {
		e->cap_adrfixups = e->cap_adrfixups ? e->cap_adrfixups * 2 : 64;
		e->adrfixups = realloc(e->adrfixups, e->cap_adrfixups * sizeof *e->adrfixups);
		if (!e->adrfixups)
			die("out of memory");
	}
	AdrFixup *f = &e->adrfixups[e->nadrfixups++];
	f->pc_off = pc_off;
	f->owner_bid = owner_bid;
}

static void
me_add_fixup(ME *e, uint32_t pc_off, uint32_t target_bid, uint32_t base, uint8_t imm)
{
	if (e->nfixups == e->cap_fixups) {
		e->cap_fixups = e->cap_fixups ? e->cap_fixups * 2 : 64;
		e->fixups = realloc(e->fixups, e->cap_fixups * sizeof *e->fixups);
		if (!e->fixups)
			die("out of memory");
	}
	BrFixup *f = &e->fixups[e->nfixups++];
	f->pc_off = pc_off;
	f->target_bid = target_bid;
	f->base = base;
	f->src_bid = 0;
	f->imm = imm;
}

static uint64_t
me_slot(Ref r, ME *e)
{
	int s = rsval(r);
	if (s == -1)
		return 16 + e->frame;
	if (s < 0) {
		if (e->fn->vararg && M.obj_fmt == OBJ_COFF)
			return 16 + e->frame + 64 - (uint64_t)(s + 2);
		if (e->fn->vararg && M.obj_fmt == OBJ_ELF)
			return 16 + e->frame + 192 - (uint64_t)(s + 2);
		return 16 + e->frame - (uint64_t)(s + 2);
	}
	return 16 + e->padding + 4 * (uint64_t)s;
}

static void
me_framelayout(ME *e)
{
	int *r;
	uint o;
	uint64_t f;

	for (o = 0, r = arm64_rclob; *r >= 0; r++)
		o += 1 & (e->fn->reg >> *r);
	f = e->fn->slot;
	f = (f + 3) & -4;
	o += o & 1;
	e->padding = (uint)(4 * (f - e->fn->slot));
	e->frame = 4 * f + 8 * o;
	if (M.obj_fmt == OBJ_COFF)
		e->padding += 8 * o;
}

static void
me_loadaddr(const Con *c, int rd_r, const ArmPageoffLs *pl)
{
	uint32_t rd = greg(rd_r);
	const char *l = str(c->sym.id);
	if (M.layout_only) {
		/* ELF SThr emits mrs + 2 adds (12 B); all other symbol addresses emit 2 insns (8 B). */
		emit_u32(0);
		emit_u32(0);
		if (M.obj_fmt == OBJ_ELF && c->sym.type == SThr)
			emit_u32(0);
		return;
	}
	uint32_t sym = sym_ref_qbe(l, "");
	int64_t off = c->bits.i;
	uint32_t pc;
	uint32_t lo = 0x91000000u | (rd << 5) | rd;
	if (pl) {
		uint32_t rt = pl->val_zero ? 31u : pl->val_fp ? freg(pl->val_r) : greg(pl->val_r);
		lo = pl->enc | (rd << 5) | rt;
	}

	if (M.obj_fmt == OBJ_ELF) {
		switch (c->sym.type) {
		default:
			die("elf: unreachable sym type");
		case SGlo: {
			pc = text_pos();
			emit_u32(0x90000000u | rd); /* adrp Xd, sym + off */
			uint32_t type = R_AARCH64_ADD_ABS_LO12_NC;
			if (pl) {
				switch (pl->sz) {
				case 1: type = R_AARCH64_LDST8_ABS_LO12_NC; break;
				case 2: type = R_AARCH64_LDST16_ABS_LO12_NC; break;
				case 4: type = R_AARCH64_LDST32_ABS_LO12_NC; break;
				case 8: type = R_AARCH64_LDST64_ABS_LO12_NC; break;
				default: die("invalid pageoff access size");
				}
			}
			sec_add_reloc_ex(M.cur_text_sec, (int32_t)pc, sym, 1, 2, 1, R_AARCH64_ADR_PREL_PG_HI21, off);
			pc = text_pos();
			emit_u32(lo);
			sec_add_reloc_ex(M.cur_text_sec, (int32_t)pc, sym, 0, 2, 1, type, off);
			break;
		}
		case SExt:
			pc = text_pos();
			emit_u32(0x90000000u | rd); /* adrp Xd, :got:sym + off */
			sec_add_reloc_ex(M.cur_text_sec, (int32_t)pc, sym, 1, 2, 1, R_AARCH64_ADR_GOT_PAGE, off);
			pc = text_pos();
			emit_u32(0xf9400000u | (rd << 5) | rd); /* ldr Xd, [Xd, #:got_lo12:sym + off] */
			sec_add_reloc_ex(M.cur_text_sec, (int32_t)pc, sym, 0, 2, 1, R_AARCH64_LD64_GOT_LO12_NC, off);
			break;
		case SThr:
			emit_u32(0xd53bd040u | rd); /* mrs Xd, tpidr_el0 */
			pc = text_pos();
			emit_u32(0x91400000u | (rd << 5) | rd); /* add Xd, Xd, #:tprel_hi12:sym + off, lsl #12 */
			sec_add_reloc_ex(M.cur_text_sec, (int32_t)pc, sym, 0, 2, 1, R_AARCH64_TLSLE_ADD_TPREL_HI12, off);
			pc = text_pos();
			emit_u32(0x91000000u | (rd << 5) | rd); /* add Xd, Xd, #:tprel_lo12_nc:sym + off */
			sec_add_reloc_ex(M.cur_text_sec, (int32_t)pc, sym, 0, 2, 1, R_AARCH64_TLSLE_ADD_TPREL_LO12_NC, off);
			break;
		case SExtThr:
			die("extern thread unavailable on arm64");
		}
		return;
	}

	if (M.obj_fmt == OBJ_COFF) {
		if (c->sym.type != SGlo)
			die("extern/thread unsupported on arm64_win");
		pc = text_pos();
		emit_u32(0x90000000u | rd); /* adrp Xd, sym */
		sec_add_reloc(M.cur_text_sec, (int32_t)pc, sym, 0, 2, 1, IMAGE_REL_ARM64_PAGEBASE_REL21);
		pc = text_pos();
		emit_u32(lo);
		sec_add_reloc(M.cur_text_sec, (int32_t)pc, sym, 0, 2, 1,
			pl ? IMAGE_REL_ARM64_PAGEOFFSET_12L : IMAGE_REL_ARM64_PAGEOFFSET_12A);
		if (off == 0)
			return;
		uint64_t a = off < 0 ? -(uint64_t)off : (uint64_t)off;
		if (a > 0xffffffULL) {
			uint32_t tr = (rd == 17u) ? 16u : 17u;
			uint64_t u = (uint64_t)off;
			if (tr == 16u)
				emit_u32(0x9e670000u | (16u << 5) | 31u); /* fmov d31, x16 */
			enc_movz(1, tr, (uint16_t)(u & 0xffffu), 0);
			for (int sh = 16; sh < 64; sh += 16)
				if ((u >> sh) & 0xffffu)
					enc_movk(1, tr, (uint16_t)((u >> sh) & 0xffffu), (uint32_t)(sh / 16));
			emit_u32(0x8b000000u | (tr << 16) | (rd << 5) | rd); /* add Xd, Xd, Xt */
			if (tr == 16u)
				emit_u32(0x9e660000u | (31u << 5) | 16u); /* fmov x16, d31 */
			return;
		}
		if (a >> 12) {
			if (off < 0)
				enc_sub_imm(1, rd, rd, a & ~0xfffULL);
			else
				enc_add_imm(1, rd, rd, a & ~0xfffULL);
		}
		if (a & 0xfffULL) {
			if (off < 0)
				enc_sub_imm(1, rd, rd, a & 0xfffULL);
			else
				enc_add_imm(1, rd, rd, a & 0xfffULL);
		}
		return;
	}

	if (off != 0) {
		if (off < -(1LL << 23) || off >= (1LL << 23))
			die("macho: symbol addend out of 24-bit range: %" PRIi64, off);
	}

	switch (c->sym.type) {
	default:
		die("macho: unreachable sym type");
	case SGlo:
		pc = text_pos();
		emit_u32(0x90000000u | rd); /* adrp Xd, sym@page */
		if (off != 0)
			sec_add_reloc(M.cur_text_sec, (int32_t)pc, (uint32_t)off & 0x00ffffffu, 0, 2, 0, ARM64_RELOC_ADDEND);
		sec_add_reloc(M.cur_text_sec, (int32_t)pc, sym, 1, 2, 1, ARM64_RELOC_PAGE21);

		pc = text_pos();
		emit_u32(lo);
		if (off != 0)
			sec_add_reloc(M.cur_text_sec, (int32_t)pc, (uint32_t)off & 0x00ffffffu, 0, 2, 0, ARM64_RELOC_ADDEND);
		sec_add_reloc(M.cur_text_sec, (int32_t)pc, sym, 0, 2, 1, ARM64_RELOC_PAGEOFF12);
		break;
	case SExtThr:
	case SThr:
		pc = text_pos();
		emit_u32(0x90000000u | rd); /* adrp Xd, sym@tlvppage */
		sec_add_reloc(M.cur_text_sec, (int32_t)pc, sym, 1, 2, 1, ARM64_RELOC_TLVP_LOAD_PAGE21);

		pc = text_pos();
		emit_u32(0xf9400000u | (rd << 5) | rd); /* ldr Xd, [Xd, sym@tlvppageoff] */
		sec_add_reloc(M.cur_text_sec, (int32_t)pc, sym, 0, 2, 1, ARM64_RELOC_TLVP_LOAD_PAGEOFF12);
		break;
	case SExt:
		pc = text_pos();
		emit_u32(0x90000000u | rd); /* adrp Xd, sym@gotpage */
		if (off != 0)
			sec_add_reloc(M.cur_text_sec, (int32_t)pc, (uint32_t)off & 0x00ffffffu, 0, 2, 0, ARM64_RELOC_ADDEND);
		sec_add_reloc(M.cur_text_sec, (int32_t)pc, sym, 1, 2, 1, ARM64_RELOC_GOT_LOAD_PAGE21);

		pc = text_pos();
		emit_u32(0xf9400000u | (rd << 5) | rd); /* ldr Xd, [Xd, sym@gotpageoff] */
		if (off != 0)
			sec_add_reloc(M.cur_text_sec, (int32_t)pc, (uint32_t)off & 0x00ffffffu, 0, 2, 0, ARM64_RELOC_ADDEND);
		sec_add_reloc(M.cur_text_sec, (int32_t)pc, sym, 0, 2, 1, ARM64_RELOC_GOT_LOAD_PAGEOFF12);
		break;
	}
}

static void
me_loadcon(Con *c, int r, int k)
{
	int64_t n = c->bits.i;
	int w = KWIDE(k);

	if (c->type == CAddr) {
		me_loadaddr(c, r, NULL);
		return;
	}
	assert(c->type == CBits);
	if (KBASE(k) == 1) {
		uint32_t rd = freg(r);
		assert(arm64_fpimm(c, k));
		if (k == Kd) {
			if (n == 0) {
				emit_u32(0x9e6703e0u | rd); /* fmov Dd, xzr */
				return;
			}
			uint32_t imm8 = encode_fp8(c, Kd);
			emit_u32(0x1e601000u | (imm8 << 13) | rd);
		} else {
			if ((uint32_t)n == 0) {
				emit_u32(0x1e2703e0u | rd); /* fmov Sd, wzr */
				return;
			}
			uint32_t imm8 = encode_fp8(c, Ks);
			emit_u32(0x1e201000u | (imm8 << 13) | rd);
		}
		return;
	}

	uint32_t rd = greg(r);
	if (!w)
		n = (int32_t)n;
	if (n >= 0 && n <= 0xffff) {
		enc_movz(w, rd, (uint16_t)n, 0);
	} else if ((n | 0xffff) == -1) {
		enc_movn(w, rd, (uint16_t)(~n & 0xffff), 0);
	} else if (arm64_logimm((uint64_t)n, k)) {
		uint32_t N, immr, imms;
		int ok = encode_logimm((uint64_t)n, w, &N, &immr, &imms);
		assert(ok);
		uint32_t sf = w ? 1u : 0u;
		/* orr rd, xzr/wzr, #imm */
		emit_u32(0x320003e0u | (sf << 31) | (N << 22) | (immr << 16) | (imms << 10) | rd);
	} else {
		enc_movz(w, rd, (uint16_t)(n & 0xffff), 0);
		uint64_t u = w ? (uint64_t)n : (uint64_t)(uint32_t)n;
		int64_t sn = n;
		for (int sh = 16; (sn >>= 16) != 0; sh += 16) {
			if ((!w && sh == 32) || sh == 64)
				break;
			enc_movk(w, rd, (uint16_t)((u >> sh) & 0xffffu), (uint32_t)(sh / 16));
		}
	}
}

static void me_emitins(Ins *i, ME *e);

static int
me_fixarg(Ref *pr, int sz, int t, ME *e)
{
	Ref r = *pr;
	if (rtype(r) == RSlot) {
		uint64_t s = me_slot(r, e);
		if (s > (uint64_t)sz * 4095u || s % sz != 0) {
			if (t < 0)
				return 1;
			Ins i = { .op = Oaddr, .cls = Kl, .to = TMP(t), .arg = { r, R } };
			me_emitins(&i, e);
			*pr = TMP(t);
		}
	}
	return 0;
}

static void
me_emit_mem(uint32_t imm_base_op, uint32_t reg_base_op, uint32_t rt, int sz, Ref mref, ME *e)
{
	switch (rtype(mref)) {
	default:
		die("macho: unhandled mem ref");
	case RTmp: {
		uint32_t rn = greg(mref.val);
		emit_u32(imm_base_op | (rn << 5) | rt);
		break;
	}
	case RSlot: {
		uint64_t off = me_slot(mref, e);
		assert((off % (uint64_t)sz) == 0 && off / (uint64_t)sz <= 4095u);
		uint32_t imm12 = (uint32_t)(off / (uint64_t)sz);
		emit_u32(imm_base_op | (imm12 << 10) | (29u << 5) | rt);
		break;
	}
	case RMem: {
		Mem *m = &e->fn->mem[mref.val];
		uint32_t rn = greg(m->base.val);
		if (req(m->index, R)) {
			int64_t off = m->offset.bits.i;
			if (off < 0) {
				assert(off >= -256);
				uint32_t imm9 = (uint32_t)off & 0x1ffu;
				emit_u32((imm_base_op & ~(1u << 24)) | (imm9 << 12) | (rn << 5) | rt);
				break;
			}
			assert((off % sz) == 0 && (off / sz) <= 4095);
			uint32_t imm12 = (uint32_t)(off / sz);
			emit_u32(imm_base_op | (imm12 << 10) | (rn << 5) | rt);
		} else {
			int sxtw = m->scale < 0;
			int sc = sxtw ? -m->scale : m->scale;
			uint32_t rm = greg(m->index.val);
			uint32_t S = (sc > 1) ? 1u : 0u;
			uint32_t op = reg_base_op;
			if (sxtw)
				op = (op & ~(7u << 13)) | (6u << 13);
			emit_u32(op | (rm << 16) | (S << 12) | (rn << 5) | rt);
		}
		break;
	}
	}
}

static void
me_emitins(Ins *i, ME *e)
{
	int k = i->cls;
	int is64 = KWIDE(k);
	uint32_t sf = is64 ? 1u : 0u;
	uint32_t ftype = (k == Kd) ? 1u : 0u;

	if (isload(i->op))
		me_fixarg(&i->arg[0], loadsz(i), IP1, e);
	if (isstore(i->op)) {
		if (me_fixarg(&i->arg[1], storesz(i), -1, e)) {
			if (req(i->arg[0], TMP(IP1))) {
				if (i->op == Ostorel) {
					emit_u32(0x9e670000u | (17u << 5) | 31u); /* fmov d31, x17 */
					i->op = Ostored;
				} else {
					emit_u32(0x1e270000u | (17u << 5) | 31u); /* fmov s31, w17 */
					i->op = Ostores;
				}
				i->arg[0] = TMP(V31);
			}
			me_fixarg(&i->arg[1], storesz(i), IP1, e);
		}
	}

	switch (i->op) {
	default:
		if (i->op >= Oflag && i->op <= Oflag1) {
			int c = (int)i->op - Oflag;
			uint32_t rd = greg(i->to.val);
			uint32_t cc = cmp_cc[c][0];
			/* cset rd, cc == csinc rd, xzr, xzr, inv(cc) */
			emit_u32(0x1a9f07e0u | (sf << 31) | (((cc ^ 1u) & 0xfu) << 12) | rd);
			break;
		}
		if (i->op >= Oxsel && i->op <= Oxsel1) {
			int c = (int)i->op - Oxsel;
			uint32_t cc = cmp_cc[c][0];
			if (KBASE(k) == 1) {
				/* fcsel rd, rn, rm, cc */
				emit_u32(0x1e200c00u | (ftype << 22)
					| (freg(i->arg[1].val) << 16)
					| (cc << 12)
					| (freg(i->arg[0].val) << 5)
					| freg(i->to.val));
			} else {
				uint32_t rd = greg(i->to.val);
				uint32_t rn = greg(i->arg[0].val);
				uint32_t rm = greg(i->arg[1].val);
				/* csel rd, rn, rm, cc */
				emit_u32(0x1a800000u | (sf << 31) | (rm << 16) | (cc << 12) | (rn << 5) | rd);
			}
			break;
		}
		die("macho: unhandled op %s(%c)", optab[i->op].name, "wlsd"[k]);

	case Onop:
	case Odbgloc:
		break;

	case Oadd:
		if (KBASE(k) == 1) {
			emit_u32(0x1e202800u | (ftype << 22) | (freg(i->arg[1].val) << 16)
				| (freg(i->arg[0].val) << 5) | freg(i->to.val));
		} else if (rtype(i->arg[1]) == RCon) {
			Con *pc = &e->fn->con[i->arg[1].val];
			enc_add_imm(is64, greg(i->to.val), greg(i->arg[0].val), (uint64_t)pc->bits.i);
		} else {
			enc_add_reg(is64, i->to.val, i->arg[0].val, i->arg[1].val);
		}
		break;

	case Osub:
		if (KBASE(k) == 1) {
			emit_u32(0x1e203800u | (ftype << 22) | (freg(i->arg[1].val) << 16)
				| (freg(i->arg[0].val) << 5) | freg(i->to.val));
		} else if (rtype(i->arg[1]) == RCon) {
			Con *pc = &e->fn->con[i->arg[1].val];
			enc_sub_imm(is64, greg(i->to.val), greg(i->arg[0].val), (uint64_t)pc->bits.i);
		} else {
			enc_sub_reg(is64, i->to.val, i->arg[0].val, i->arg[1].val);
		}
		break;

	case Oneg:
		if (KBASE(k) == 1) {
			emit_u32(0x1e214000u | (ftype << 22) | (freg(i->arg[0].val) << 5) | freg(i->to.val));
		} else {
			/* neg rd, rm == sub rd, xzr/wzr, rm */
			emit_u32(0x4b0003e0u | (sf << 31) | (greg(i->arg[0].val) << 16) | greg(i->to.val));
		}
		break;

	case Osqrt:
		emit_u32(0x1e21c000u | (ftype << 22) | (freg(i->arg[0].val) << 5) | freg(i->to.val));
		break;

	case Ofloor:
		emit_u32(0x1e254000u | (ftype << 22) | (freg(i->arg[0].val) << 5) | freg(i->to.val));
		break;

	case Oceil:
		emit_u32(0x1e24c000u | (ftype << 22) | (freg(i->arg[0].val) << 5) | freg(i->to.val));
		break;

	case Otrunc:
		emit_u32(0x1e25c000u | (ftype << 22) | (freg(i->arg[0].val) << 5) | freg(i->to.val));
		break;

	case Oand:
	case Oor:
	case Oxor: {
		uint32_t rd = greg(i->to.val);
		uint32_t rn = greg(i->arg[0].val);
		if (rtype(i->arg[1]) == RCon) {
			Con *pc = &e->fn->con[i->arg[1].val];
			uint64_t n = (uint64_t)pc->bits.i;
			if (!is64)
				n = (uint32_t)n;
			uint32_t N, immr, imms;
			int ok = encode_logimm(n, is64, &N, &immr, &imms);
			assert(ok);
			uint32_t base = (i->op == Oand) ? 0x12000000u
				: (i->op == Oor) ? 0x32000000u : 0x52000000u;
			emit_u32(base | (sf << 31) | (N << 22) | (immr << 16) | (imms << 10) | (rn << 5) | rd);
		} else {
			uint32_t rm = greg(i->arg[1].val);
			uint32_t base = (i->op == Oand) ? 0x0a000000u
				: (i->op == Oor) ? 0x2a000000u : 0x4a000000u;
			emit_u32(base | (sf << 31) | (rm << 16) | (rn << 5) | rd);
		}
		break;
	}

	case Oshl:
	case Oshr:
	case Osar: {
		uint32_t rd = greg(i->to.val);
		uint32_t rn = greg(i->arg[0].val);
		if (rtype(i->arg[1]) == RCon) {
			uint32_t width = is64 ? 64u : 32u;
			uint32_t sh = (uint32_t)e->fn->con[i->arg[1].val].bits.i & (width - 1u);
			uint32_t immr, imms, base;
			if (i->op == Oshl) {
				immr = (width - sh) & (width - 1u);
				imms = width - 1u - sh;
				base = 0x53000000u; /* UBFM */
			} else if (i->op == Oshr) {
				immr = sh;
				imms = width - 1u;
				base = 0x53000000u; /* UBFM */
			} else {
				immr = sh;
				imms = width - 1u;
				base = 0x13000000u; /* SBFM */
			}
			emit_u32(base | (sf << 31) | (sf << 22) | (immr << 16) | (imms << 10) | (rn << 5) | rd);
		} else {
			uint32_t rm = greg(i->arg[1].val);
			uint32_t base = (i->op == Oshl) ? 0x1ac02000u
				: (i->op == Oshr) ? 0x1ac02400u : 0x1ac02800u;
			emit_u32(base | (sf << 31) | (rm << 16) | (rn << 5) | rd);
		}
		break;
	}

	case Oror: {
		uint32_t rd = greg(i->to.val);
		uint32_t rn = greg(i->arg[0].val);
		if (rtype(i->arg[1]) == RCon) {
			uint32_t width = is64 ? 64u : 32u;
			uint32_t sh = (uint32_t)e->fn->con[i->arg[1].val].bits.i & (width - 1u);
			/* EXTR rd, rn, rn, #sh (alias: ror rd, rn, #sh) */
			emit_u32(0x13800000u | (sf << 31) | (sf << 22) | (rn << 16) | (sh << 10) | (rn << 5) | rd);
		} else {
			uint32_t rm = greg(i->arg[1].val);
			/* RORV rd, rn, rm (alias: ror rd, rn, rm) */
			emit_u32(0x1ac02c00u | (sf << 31) | (rm << 16) | (rn << 5) | rd);
		}
		break;
	}

	case Omul:
		if (KBASE(k) == 1) {
			emit_u32(0x1e200800u | (ftype << 22) | (freg(i->arg[1].val) << 16)
				| (freg(i->arg[0].val) << 5) | freg(i->to.val));
		} else {
			/* mul rd, rn, rm == madd rd, rn, rm, xzr */
			emit_u32(0x1b007c00u | (sf << 31) | (greg(i->arg[1].val) << 16)
				| (greg(i->arg[0].val) << 5) | greg(i->to.val));
		}
		break;

	case Osmulh:
		/* smulh rd, rn, rm */
		emit_u32(0x9b407c00u | (greg(i->arg[1].val) << 16)
			| (greg(i->arg[0].val) << 5) | greg(i->to.val));
		break;

	case Oumulh:
		/* umulh rd, rn, rm */
		emit_u32(0x9bc07c00u | (greg(i->arg[1].val) << 16)
			| (greg(i->arg[0].val) << 5) | greg(i->to.val));
		break;

	case Octz:
		/* rbit rd, rn; clz rd, rd (ARMv8.0: clz 0 = 32 / 64) */
		emit_u32(0x5ac00000u | (sf << 31)
			| (greg(i->arg[0].val) << 5) | greg(i->to.val));
		emit_u32(0x5ac01000u | (sf << 31)
			| (greg(i->to.val) << 5) | greg(i->to.val));
		break;

	case Obswap:
		/* rev wd, wn (0x5ac00800) / rev xd, xn (0xdac00c00) */
		emit_u32((sf ? 0xdac00c00u : 0x5ac00800u)
			| (greg(i->arg[0].val) << 5) | greg(i->to.val));
		break;

	case Oclz:
		/* clz rd, rn */
		emit_u32(0x5ac01000u | (sf << 31)
			| (greg(i->arg[0].val) << 5) | greg(i->to.val));
		break;

	case Odiv:
		if (KBASE(k) == 1) {
			emit_u32(0x1e201800u | (ftype << 22) | (freg(i->arg[1].val) << 16)
				| (freg(i->arg[0].val) << 5) | freg(i->to.val));
		} else {
			emit_u32(0x1ac00c00u | (sf << 31) | (greg(i->arg[1].val) << 16)
				| (greg(i->arg[0].val) << 5) | greg(i->to.val));
		}
		break;

	case Oudiv:
		emit_u32(0x1ac00800u | (sf << 31) | (greg(i->arg[1].val) << 16)
			| (greg(i->arg[0].val) << 5) | greg(i->to.val));
		break;

	case Orem:
	case Ourem: {
		uint32_t rd = greg(i->to.val);
		uint32_t rn = greg(i->arg[0].val);
		uint32_t rm = greg(i->arg[1].val);
		uint32_t ip1 = greg(IP1);
		uint32_t divop = (i->op == Orem) ? 0x1ac00c00u : 0x1ac00800u;
		emit_u32(divop | (sf << 31) | (rm << 16) | (rn << 5) | ip1);
		/* msub rd, ip1, rm, rn */
		emit_u32(0x1b008000u | (sf << 31) | (rm << 16) | (rn << 10) | (ip1 << 5) | rd);
		break;
	}

	case Ocopy:
		if (req(i->to, i->arg[0]))
			break;
		if (rtype(i->to) == RSlot) {
			Ref r = i->to;
			if (!isreg(i->arg[0])) {
				i->to = TMP(KBASE(k) == 0 ? IP1 : V31);
				me_emitins(i, e);
				i->arg[0] = i->to;
			}
			i->op = Ostorew + k;
			i->cls = Kw;
			i->arg[1] = r;
			me_emitins(i, e);
			break;
		}
		assert(isreg(i->to) || req(i->to, TMP(V31)));
		switch (rtype(i->arg[0])) {
		case RCon:
			me_loadcon(&e->fn->con[i->arg[0].val], i->to.val, k);
			break;
		case RSlot:
			i->op = Oload;
			me_emitins(i, e);
			break;
		default:
			assert(i->to.val != IP1);
			if (KBASE(k) == 1)
				emit_u32(0x1e204000u | (ftype << 22) | (freg(i->arg[0].val) << 5) | freg(i->to.val));
			else
				enc_mov_reg(is64, i->to.val, i->arg[0].val);
			break;
		}
		break;

	case Oswap:
		if (!isreg(i->arg[0]) || !isreg(i->arg[1]))
			die("macho: invalid Oswap operand");
		if (KBASE(k) == 1) {
			uint32_t r0 = freg(i->arg[0].val);
			uint32_t r1 = freg(i->arg[1].val);
			emit_u32(0x1e204000u | (ftype << 22) | (r0 << 5) | 31u);
			emit_u32(0x1e204000u | (ftype << 22) | (r1 << 5) | r0);
			emit_u32(0x1e204000u | (ftype << 22) | (31u << 5) | r1);
		} else {
			enc_mov_reg(is64, IP1, i->arg[0].val);
			enc_mov_reg(is64, i->arg[0].val, i->arg[1].val);
			enc_mov_reg(is64, i->arg[1].val, IP1);
		}
		break;

	case Ostoreb: me_emit_mem(0x39000000u, 0x38206800u, rtype(i->arg[0]) == RCon ? 31u : greg(i->arg[0].val), 1, i->arg[1], e); break;
	case Ostoreh: me_emit_mem(0x79000000u, 0x78206800u, rtype(i->arg[0]) == RCon ? 31u : greg(i->arg[0].val), 2, i->arg[1], e); break;
	case Ostorew: me_emit_mem(0xb9000000u, 0xb8206800u, rtype(i->arg[0]) == RCon ? 31u : greg(i->arg[0].val), 4, i->arg[1], e); break;
	case Ostorel: me_emit_mem(0xf9000000u, 0xf8206800u, rtype(i->arg[0]) == RCon ? 31u : greg(i->arg[0].val), 8, i->arg[1], e); break;
	case Ostores: me_emit_mem(0xbd000000u, 0xbc206800u, freg(i->arg[0].val), 4, i->arg[1], e); break;
	case Ostored: me_emit_mem(0xfd000000u, 0xfc206800u, freg(i->arg[0].val), 8, i->arg[1], e); break;

	case Oloadsb:
		if (is64)
			me_emit_mem(0x39800000u, 0x38a06800u, greg(i->to.val), 1, i->arg[0], e);
		else
			me_emit_mem(0x39c00000u, 0x38e06800u, greg(i->to.val), 1, i->arg[0], e);
		break;
	case Oloadub:
		me_emit_mem(0x39400000u, 0x38606800u, greg(i->to.val), 1, i->arg[0], e);
		break;
	case Oloadsh:
		if (is64)
			me_emit_mem(0x79800000u, 0x78a06800u, greg(i->to.val), 2, i->arg[0], e);
		else
			me_emit_mem(0x79c00000u, 0x78e06800u, greg(i->to.val), 2, i->arg[0], e);
		break;
	case Oloaduh:
		me_emit_mem(0x79400000u, 0x78606800u, greg(i->to.val), 2, i->arg[0], e);
		break;
	case Oloadsw:
		if (is64)
			me_emit_mem(0xb9800000u, 0xb8a06800u, greg(i->to.val), 4, i->arg[0], e);
		else
			me_emit_mem(0xb9400000u, 0xb8606800u, greg(i->to.val), 4, i->arg[0], e);
		break;
	case Oloaduw:
		me_emit_mem(0xb9400000u, 0xb8606800u, greg(i->to.val), 4, i->arg[0], e);
		break;
	case Oload:
		switch (k) {
		case Kw: me_emit_mem(0xb9400000u, 0xb8606800u, greg(i->to.val), 4, i->arg[0], e); break;
		case Kl: me_emit_mem(0xf9400000u, 0xf8606800u, greg(i->to.val), 8, i->arg[0], e); break;
		case Ks: me_emit_mem(0xbd400000u, 0xbc606800u, freg(i->to.val), 4, i->arg[0], e); break;
		case Kd: me_emit_mem(0xfd400000u, 0xfc606800u, freg(i->to.val), 8, i->arg[0], e); break;
		}
		break;

	case Oextsb:
		emit_u32(0x13001c00u | (sf << 31) | (sf << 22) | (greg(i->arg[0].val) << 5) | greg(i->to.val));
		break;
	case Oextub:
		emit_u32(0x53001c00u | (greg(i->arg[0].val) << 5) | greg(i->to.val));
		break;
	case Oextsh:
		emit_u32(0x13003c00u | (sf << 31) | (sf << 22) | (greg(i->arg[0].val) << 5) | greg(i->to.val));
		break;
	case Oextuh:
		emit_u32(0x53003c00u | (greg(i->arg[0].val) << 5) | greg(i->to.val));
		break;
	case Oextsw:
		emit_u32(0x93407c00u | (greg(i->arg[0].val) << 5) | greg(i->to.val));
		break;
	case Oextuw:
		emit_u32(0x2a0003e0u | (greg(i->arg[0].val) << 16) | greg(i->to.val));
		break;

	case Oexts:
		emit_u32(0x1e22c000u | (freg(i->arg[0].val) << 5) | freg(i->to.val));
		break;
	case Otruncd:
		emit_u32(0x1e624000u | (freg(i->arg[0].val) << 5) | freg(i->to.val));
		break;

	case Ocast:
		switch (k) {
		case Kw: emit_u32(0x1e260000u | (freg(i->arg[0].val) << 5) | greg(i->to.val)); break;
		case Kl: emit_u32(0x9e660000u | (freg(i->arg[0].val) << 5) | greg(i->to.val)); break;
		case Ks: emit_u32(0x1e270000u | (greg(i->arg[0].val) << 5) | freg(i->to.val)); break;
		case Kd: emit_u32(0x9e670000u | (greg(i->arg[0].val) << 5) | freg(i->to.val)); break;
		}
		break;

	case Ostosi:
		emit_u32(0x1e380000u | (sf << 31) | (freg(i->arg[0].val) << 5) | greg(i->to.val));
		break;
	case Ostoui:
		emit_u32(0x1e390000u | (sf << 31) | (freg(i->arg[0].val) << 5) | greg(i->to.val));
		break;
	case Odtosi:
		emit_u32(0x1e780000u | (sf << 31) | (freg(i->arg[0].val) << 5) | greg(i->to.val));
		break;
	case Odtoui:
		emit_u32(0x1e790000u | (sf << 31) | (freg(i->arg[0].val) << 5) | greg(i->to.val));
		break;
	case Oswtof:
		emit_u32(0x1e220000u | (ftype << 22) | (greg(i->arg[0].val) << 5) | freg(i->to.val));
		break;
	case Ouwtof:
		emit_u32(0x1e230000u | (ftype << 22) | (greg(i->arg[0].val) << 5) | freg(i->to.val));
		break;
	case Osltof:
		emit_u32(0x9e220000u | (ftype << 22) | (greg(i->arg[0].val) << 5) | freg(i->to.val));
		break;
	case Oultof:
		emit_u32(0x9e230000u | (ftype << 22) | (greg(i->arg[0].val) << 5) | freg(i->to.val));
		break;

	case Oacmp:
	case Oacmn: {
		uint32_t rn = greg(i->arg[0].val);
		if (rtype(i->arg[1]) == RCon) {
			uint64_t n = (uint64_t)e->fn->con[i->arg[1].val].bits.i;
			uint32_t sh = 0, imm12;
			if (n & 0xfff000ULL) {
				assert(!(n & ~0xfff000ULL));
				sh = 1;
				imm12 = (uint32_t)(n >> 12);
			} else {
				assert(!(n & ~0xfffULL));
				imm12 = (uint32_t)n;
			}
			uint32_t base = (i->op == Oacmp) ? 0x7100001fu : 0x3100001fu;
			emit_u32(base | (sf << 31) | (sh << 22) | (imm12 << 10) | (rn << 5));
		} else {
			uint32_t rm = greg(i->arg[1].val);
			uint32_t base = (i->op == Oacmp) ? 0x6b00001fu : 0x2b00001fu;
			emit_u32(base | (sf << 31) | (rm << 16) | (rn << 5));
		}
		break;
	}

	case Oatst: {
		uint32_t rn = greg(i->arg[0].val);
		if (rtype(i->arg[1]) == RCon) {
			uint64_t n = (uint64_t)e->fn->con[i->arg[1].val].bits.i;
			if (!is64)
				n = (uint32_t)n;
			uint32_t N, immr, imms;
			int ok = encode_logimm(n, is64, &N, &immr, &imms);
			assert(ok);
			/* tst rn, #imm == ands wzr/xzr, rn, #imm */
			emit_u32(0x7200001fu | (sf << 31) | (N << 22) | (immr << 16) | (imms << 10) | (rn << 5));
		} else {
			uint32_t rm = greg(i->arg[1].val);
			/* tst rn, rm == ands wzr/xzr, rn, rm */
			emit_u32(0x6a00001fu | (sf << 31) | (rm << 16) | (rn << 5));
		}
		break;
	}

	case Oafcmp: {
		uint32_t rn = freg(i->arg[0].val);
		if (rtype(i->arg[1]) == RCon) {
			emit_u32(0x1e202018u | (ftype << 22) | (rn << 5));
		} else {
			uint32_t rm = freg(i->arg[1].val);
			emit_u32(0x1e202010u | (ftype << 22) | (rm << 16) | (rn << 5));
		}
		break;
	}

	case Oaddr: {
		assert(rtype(i->arg[0]) == RSlot);
		uint32_t rd = greg(i->to.val);
		uint64_t s = me_slot(i->arg[0], e);
		if (s <= 4095) {
			enc_add_imm(1, rd, 29u, s);
		} else if (s <= 65535) {
			enc_movz(1, rd, (uint16_t)s, 0);
			emit_u32(0x8b000000u | (rd << 16) | (29u << 5) | rd);
		} else {
			enc_movz(1, rd, (uint16_t)(s & 0xffffu), 0);
			enc_movk(1, rd, (uint16_t)((s >> 16) & 0xffffu), 1);
			emit_u32(0x8b000000u | (rd << 16) | (29u << 5) | rd);
		}
		break;
	}

	case Ocall:
		if (rtype(i->arg[0]) != RCon) {
			emit_u32(0xd63f0000u | (greg(i->arg[0].val) << 5)); /* blr Xn */
		} else {
			Con *c = &e->fn->con[i->arg[0].val];
			if (c->type != CAddr || (c->sym.type & SThr) || c->bits.i)
				die("macho: invalid call argument");
			if (M.layout_only) {
				emit_u32(0);
				break;
			}
			uint32_t sym = sym_ref_qbe(str(c->sym.id), "");
			uint32_t pc = text_pos();
			emit_u32(0x94000000u); /* bl sym */
			sec_add_reloc(M.cur_text_sec, (int32_t)pc, sym, 1, 2, 1,
				M.obj_fmt == OBJ_COFF ? IMAGE_REL_ARM64_BRANCH26 :
				M.obj_fmt == OBJ_ELF  ? R_AARCH64_CALL26 :
				ARM64_RELOC_BRANCH26);
		}
		break;

	case Osalloc:
		if (M.obj_fmt == OBJ_COFF) {
			/* Dynamic allocation on Windows: touch every 4 KB guard page
			 * stepping sp down to sp - arg[0]. */
			enc_sub_reg(1, IP1, SP, i->arg[0].val);     /* sub x17, sp, %0 */
			enc_sub_imm(1, 31u, 31u, 4096u);            /* sub sp, sp, #1, lsl #12 */
			emit_u32(0xeb3163ffu);                      /* cmp sp, x17 (UXTX #0) */
			emit_u32(0x54000069u);                      /* b.ls +12 (3 insns) */
			emit_u32(0xf94003ffu);                      /* ldr xzr, [sp] */
			emit_u32(0x17fffffcu);                      /* b -16 (-4 insns) */
			enc_mov_reg(1, SP, IP1);                    /* mov sp, x17 */
			emit_u32(0xf94003ffu);                      /* ldr xzr, [sp] */
		} else {
			enc_sub_reg(1, SP, SP, i->arg[0].val);
		}
		if (!req(i->to, R))
			enc_mov_reg(1, i->to.val, SP);
		break;
	}
}

static Ins *
me_can_fuse_cbz(Blk *b, Fn *fn)
{
	Ins *p;
	Con *c;

	if (b->jmp.type != Jjfieq && b->jmp.type != Jjfine)
		return 0;
	for (p = &b->ins[b->nins]; p > b->ins;) {
		--p;
		if (p->op == Onop || p->op == Odbgloc)
			continue;
		if (p->op == Oacmp && KBASE(p->cls) == 0
		&& isreg(p->arg[0]) && p->arg[0].val != SP
		&& rtype(p->arg[1]) == RCon) {
			c = &fn->con[p->arg[1].val];
			if (c->type == CBits && c->bits.i == 0)
				return p;
		}
		return 0;
	}
	return 0;
}

static Ins *
me_can_fuse_flag_cbz(Blk *b, Ins *cbz_ins, uint64_t live_out)
{
	Ins *p;

	if (!cbz_ins)
		return 0;
	for (p = cbz_ins; p > b->ins;) {
		--p;
		if (p->op == Onop || p->op == Odbgloc)
			continue;
		if (INRANGE(p->op, Oflag, Oflag1)
		&& req(p->to, cbz_ins->arg[0])
		&& (live_out & BIT(p->to.val)) == 0)
			return p;
		return 0;
	}
	return 0;
}

static int
me_mem_base_off(Ref r, Fn *fn, int *base_out, int64_t *off_out)
{
	if (rtype(r) == RTmp && isreg(r)) {
		*base_out = r.val;
		*off_out = 0;
		return 1;
	}
	if (rtype(r) == RMem) {
		Mem *m = &fn->mem[r.val];
		if (isreg(m->base) && req(m->index, R) && m->offset.type == CBits && m->offset.bits.i >= 0) {
			*base_out = m->base.val;
			*off_out = m->offset.bits.i;
			return 1;
		}
	}
	return 0;
}

static int
me_w32_def_reg(const Ins *i, int cur_reg)
{
	if (i->op == Onop || i->op == Odbgloc)
		return cur_reg;
	if (i->op == Ocopy && req(i->to, i->arg[0]))
		return cur_reg;
	if (!isreg(i->to) || i->to.val == SP || i->to.val < R0 || i->to.val > LR)
		return -1;
	switch (i->op) {
	case Oloadub:
	case Oloaduh:
	case Oloaduw:
	case Oextub:
	case Oextuh:
	case Oextuw:
		return i->to.val;
	case Oadd:
	case Osub:
	case Oneg:
	case Oand:
	case Oor:
	case Oxor:
	case Oshl:
	case Oshr:
	case Osar:
	case Oror:
	case Omul:
	case Odiv:
	case Oudiv:
	case Orem:
	case Ourem:
	case Oload:
	case Oloadsw:
	case Ocast:
	case Ostosi:
	case Ostoui:
	case Odtosi:
	case Odtoui:
	case Ocopy:
		return i->cls == Kw ? i->to.val : -1;
	default:
		if (i->cls == Kw && (INRANGE(i->op, Oflag, Oflag1) || isxsel(i->op)))
			return i->to.val;
		return -1;
	}
}

static uint64_t *
me_compute_gpr_out(Fn *fn)
{
	uint64_t *in = alloc(fn->nblk * sizeof *in);
	uint64_t *out = alloc(fn->nblk * sizeof *out);
	uint64_t call_pres = 0, all_reg = 0;
	for (int r = R19; r <= LR; r++)
		call_pres |= BIT(r);
	call_pres |= BIT(SP);
	for (int r = V8; r <= V15; r++)
		call_pres |= BIT(r);
	for (int r = R0; r <= LR; r++)
		all_reg |= BIT(r);
	all_reg |= BIT(SP);
	for (int r = V0; r <= V30; r++)
		all_reg |= BIT(r);

	/* A reverse instruction scan maps x to (x & keep) | gen.
	 * Compose its constant masks once for each block. */
	struct Transfer { uint64_t keep, gen; };
	struct Transfer *transfer = alloc(fn->nblk * sizeof *transfer);
	for (Blk *b = fn->start; b; b = b->link) {
		uint64_t keep = UINT64_MAX, gen = 0;
		for (Ins *ins = &b->ins[b->nins]; ins > b->ins;) {
			--ins;
			if (ins->op == Ocall) {
				keep &= call_pres;
				gen &= call_pres;
				if (rtype(ins->arg[1]) == RCall)
					gen |= arm64_argregs(ins->arg[1], 0) & all_reg;
				else
					gen |= BIT(R0) | BIT(R1) | BIT(R2) | BIT(R3) | BIT(R4) | BIT(R5) | BIT(R6) | BIT(R7) | BIT(R8)
						| BIT(V0) | BIT(V1) | BIT(V2) | BIT(V3) | BIT(V4) | BIT(V5) | BIT(V6) | BIT(V7);
				if (isreg(ins->arg[0]) && (all_reg & BIT(ins->arg[0].val)))
					gen |= BIT(ins->arg[0].val);
				continue;
			}
			if (isreg(ins->to) && (all_reg & BIT(ins->to.val))
			&& ins->op != Osel0 && !isxsel(ins->op)) {
				keep &= ~BIT(ins->to.val);
				gen &= ~BIT(ins->to.val);
			}
			for (int j = 0; j < 2; j++) {
				Ref a = ins->arg[j];
				if (isreg(a) && (all_reg & BIT(a.val)))
					gen |= BIT(a.val);
				else if (rtype(a) == RMem) {
					Mem *m = &fn->mem[a.val];
					if (isreg(m->base) && (all_reg & BIT(m->base.val)))
						gen |= BIT(m->base.val);
					if (isreg(m->index) && (all_reg & BIT(m->index.val)))
						gen |= BIT(m->index.val);
				}
			}
		}
		transfer[b->id] = (struct Transfer){keep, gen};
	}
	int changed;
	do {
		changed = 0;
		for (int bi = (int)fn->nblk - 1; bi >= 0; bi--) {
			Blk *b = fn->rpo[bi];
			uint64_t live = 0;
			if (b->jmp.type == Jret0) {
				live = call_pres;
				if (rtype(b->jmp.arg) == RCall)
					live |= arm64_retregs(b->jmp.arg, 0) & all_reg;
				else if (fn->retok == 1) {
					/* simpljmp saved the original return before merging. */
					if (rtype(fn->retarg) == RCall)
						live |= arm64_retregs(fn->retarg, 0) & all_reg;
				} else
					live |= BIT(R0) | BIT(R1) | BIT(V0) | BIT(V1) | BIT(V2) | BIT(V3);
			} else if (b->jmp.type == Jhlt) {
				live = 0;
			} else if (b->jmp.type == Jjtbl) {
				if (b->s1)
					live |= in[b->s1->id];
				for (uint32_t j = 0; j < b->njtbl; j++)
					live |= in[b->jtbl[j]->id];
			} else {
				if (b->s1)
					live |= in[b->s1->id];
				if (b->s2)
					live |= in[b->s2->id];
			}
			if (isreg(b->jmp.arg) && (all_reg & BIT(b->jmp.arg.val)))
				live |= BIT(b->jmp.arg.val);
			out[b->id] = live;
			live = (live & transfer[b->id].keep) | transfer[b->id].gen;
			if (live != in[b->id]) {
				in[b->id] = live;
				changed = 1;
			}
		}
	} while (changed);
	return out;
}

static int
me_reg_dead_after(Fn *fn, Ins *start, Ins *end, Ref reg, uint64_t live_out)
{
	for (Ins *ins = start; ins < end; ins++) {
		if (ins->op == Ocall)
			return 0;
		for (int j = 0; j < 2; j++) {
			Ref a = ins->arg[j];
			if (req(a, reg))
				return 0;
			if (rtype(a) == RMem) {
				Mem *m = &fn->mem[a.val];
				if (req(m->base, reg) || req(m->index, reg))
					return 0;
			}
		}
		if (req(ins->to, reg) && ins->op != Osel0 && !isxsel(ins->op))
			return 1;
	}
	return (live_out & BIT(reg.val)) == 0;
}

static void
me_condbr(ME *e, uint32_t base, uint32_t bid)
{
	if (!e->far) {
		me_add_fixup(e, text_pos(), bid, base, 19);
		emit_u32(base);
		return;
	}
	/* Invert condition and branch +8 bytes (imm19 = 2) over the 26-bit b. */
	uint32_t inv = ((base & 0x7e000000u) == 0x34000000u) ? (base ^ (1u << 24)) : (base ^ 1u);
	emit_u32(inv | (2u << 5));
	me_add_fixup(e, text_pos(), bid, 0x14000000u, 26);
	emit_u32(0x14000000u);
}

/* ---- ARM64 Windows prologue/epilogue & SEH unwind codes ---- */

static void
unw_push(UnwOp *arr, int *cnt, const uint8_t *b, uint8_t len)
{
	if (!arr)
		return;
	if (*cnt >= 64)
		die("coff: too many ARM64 unwind codes in prologue/epilogue");
	UnwOp *op = &arr[(*cnt)++];
	for (uint8_t k = 0; k < len; k++)
		op->bytes[k] = b[k];
	op->len = len;
}

static void
unw_alloc(UnwOp *arr, int *cnt, uint64_t n)
{
	if (!arr)
		return;
	assert(n > 0 && (n & 15ULL) == 0);
	uint64_t s = n >> 4;
	if (s < 32ULL) {
		uint8_t b[1] = { (uint8_t)s };
		unw_push(arr, cnt, b, 1);
	} else if (s < 2048ULL) {
		uint8_t b[2] = { (uint8_t)(0xc0u | (s >> 8)), (uint8_t)(s & 0xffu) };
		unw_push(arr, cnt, b, 2);
	} else if (s < 0x1000000ULL) {
		uint8_t b[4] = {
			0xe0u,
			(uint8_t)((s >> 16) & 0xffu),
			(uint8_t)((s >> 8) & 0xffu),
			(uint8_t)(s & 0xffu)
		};
		unw_push(arr, cnt, b, 4);
	} else {
		die("coff: stack allocation %" PRIu64 " exceeds ARM64 SEH limit", n);
	}
}

static void
unw_save_fplr_x(UnwOp *arr, int *cnt, uint64_t off)
{
	if (!arr)
		return;
	assert(off >= 8 && off <= 512 && (off & 7ULL) == 0);
	uint8_t b[1] = { (uint8_t)(0x80u | ((off / 8u) - 1u)) };
	unw_push(arr, cnt, b, 1);
}

static void
unw_save_regp(UnwOp *arr, int *cnt, uint32_t xreg, uint64_t off)
{
	if (!arr)
		return;
	assert(xreg >= 19 && xreg <= 28 && (off & 7ULL) == 0 && (off / 8u) <= 63u);
	uint16_t w = (uint16_t)(0xc800u | ((xreg - 19u) << 6) | (off / 8u));
	uint8_t b[2] = { (uint8_t)(w >> 8), (uint8_t)(w & 0xffu) };
	unw_push(arr, cnt, b, 2);
}

static void
unw_save_reg(UnwOp *arr, int *cnt, uint32_t xreg, uint64_t off)
{
	if (!arr)
		return;
	assert(xreg >= 19 && xreg <= 28 && (off & 7ULL) == 0 && (off / 8u) <= 63u);
	uint16_t w = (uint16_t)(0xd000u | ((xreg - 19u) << 6) | (off / 8u));
	uint8_t b[2] = { (uint8_t)(w >> 8), (uint8_t)(w & 0xffu) };
	unw_push(arr, cnt, b, 2);
}

static void
unw_save_fregp(UnwOp *arr, int *cnt, uint32_t dreg, uint64_t off)
{
	if (!arr)
		return;
	assert(dreg >= 8 && dreg <= 15 && (off & 7ULL) == 0 && (off / 8u) <= 63u);
	uint16_t w = (uint16_t)(0xd800u | ((dreg - 8u) << 6) | (off / 8u));
	uint8_t b[2] = { (uint8_t)(w >> 8), (uint8_t)(w & 0xffu) };
	unw_push(arr, cnt, b, 2);
}

static void
unw_save_freg(UnwOp *arr, int *cnt, uint32_t dreg, uint64_t off)
{
	if (!arr)
		return;
	assert(dreg >= 8 && dreg <= 15 && (off & 7ULL) == 0 && (off / 8u) <= 63u);
	uint16_t w = (uint16_t)(0xdc00u | ((dreg - 8u) << 6) | (off / 8u));
	uint8_t b[2] = { (uint8_t)(w >> 8), (uint8_t)(w & 0xffu) };
	unw_push(arr, cnt, b, 2);
}

static void
unw_set_fp(UnwOp *arr, int *cnt)
{
	uint8_t b[1] = { 0xe1u };
	unw_push(arr, cnt, b, 1);
}

static void
unw_nop(UnwOp *arr, int *cnt)
{
	uint8_t b[1] = { 0xe3u };
	unw_push(arr, cnt, b, 1);
}

static void
me_winmovx16(uint64_t n, UnwOp *uarr, int *ucnt)
{
	enc_movz(1, 16u, (uint16_t)(n & 0xffffu), 0);
	unw_nop(uarr, ucnt);
	if (n >> 16) {
		enc_movk(1, 16u, (uint16_t)((n >> 16) & 0xffffu), 1);
		unw_nop(uarr, ucnt);
	}
	if (n >> 32)
		die("arm64_win: stack frame too large");
}

static void
me_winspadj(int is_add, uint64_t n, UnwOp *uarr, int *ucnt)
{
	if (n == 0)
		return;
	if (n <= 0xffffffULL) {
		if (n >> 12) {
			if (is_add)
				enc_add_imm(1, 31u, 31u, n & ~0xfffULL);
			else
				enc_sub_imm(1, 31u, 31u, n & ~0xfffULL);
			unw_alloc(uarr, ucnt, n & ~0xfffULL);
		}
		if (n & 0xfffULL) {
			if (is_add)
				enc_add_imm(1, 31u, 31u, n & 0xfffULL);
			else
				enc_sub_imm(1, 31u, 31u, n & 0xfffULL);
			unw_alloc(uarr, ucnt, n & 0xfffULL);
		}
		return;
	}
	me_winmovx16(n, uarr, ucnt);
	if (is_add)
		enc_add_reg(1, SP, SP, IP0);
	else
		enc_sub_reg(1, SP, SP, IP0);
	unw_alloc(uarr, ucnt, n);
}

static void
me_winprobe(uint64_t n, UnwOp *uarr, int *ucnt)
{
	me_winmovx16(n, uarr, ucnt);
	enc_sub_reg(1, IP0, SP, IP0);      /* sub x16, sp, x16 */
	unw_nop(uarr, ucnt);
	enc_mov_reg(1, IP1, SP);           /* mov x17, sp */
	unw_nop(uarr, ucnt);
	enc_sub_imm(1, 17u, 17u, 4096u);   /* sub x17, x17, #1, lsl #12 */
	unw_nop(uarr, ucnt);
	emit_u32(0xeb10023fu);             /* cmp x17, x16 */
	unw_nop(uarr, ucnt);
	emit_u32(0x54000069u);             /* b.ls +12 (3 insns) */
	unw_nop(uarr, ucnt);
	emit_u32(0xf940023fu);             /* ldr xzr, [x17] */
	unw_nop(uarr, ucnt);
	emit_u32(0x17fffffcu);             /* b -16 (-4 insns) */
	unw_nop(uarr, ucnt);
	emit_u32(0xf940021fu);             /* ldr xzr, [x16] */
	unw_nop(uarr, ucnt);
}

static void
me_wincsave(ME *e, int ld, UnwOp *uarr, int *ucnt)
{
	int saved[NCLR], nsaved = 0;
	for (int *r = arm64_rclob; *r >= 0; r++)
		if (e->fn->reg & BIT(*r))
			saved[nsaved++] = *r;
	for (int k = 0; k < nsaved; ) {
		int r0 = saved[k];
		int fp = r0 >= V0;
		uint64_t off = 16 + 8 * (uint64_t)k;
		int pair = k + 1 < nsaved && saved[k + 1] == r0 + 1
			&& (saved[k + 1] >= V0) == fp;
		if (pair) {
			uint32_t imm7 = (uint32_t)(off / 8u) & 0x7fu;
			if (fp) {
				uint32_t d0 = freg(r0), d1 = freg(r0 + 1);
				emit_u32((ld ? 0x6d400000u : 0x6d000000u) | (imm7 << 15) | (d1 << 10) | (31u << 5) | d0);
				unw_save_fregp(uarr, ucnt, d0, off);
			} else {
				uint32_t x0 = greg(r0), x1 = greg(r0 + 1);
				emit_u32((ld ? 0xa9400000u : 0xa9000000u) | (imm7 << 15) | (x1 << 10) | (31u << 5) | x0);
				unw_save_regp(uarr, ucnt, x0, off);
			}
			k += 2;
		} else {
			uint32_t imm12 = (uint32_t)(off / 8u);
			if (fp) {
				uint32_t d0 = freg(r0);
				emit_u32((ld ? 0xfd400000u : 0xfd000000u) | (imm12 << 10) | (31u << 5) | d0);
				unw_save_freg(uarr, ucnt, d0, off);
			} else {
				uint32_t x0 = greg(r0);
				emit_u32((ld ? 0xf9400000u : 0xf9000000u) | (imm12 << 10) | (31u << 5) | x0);
				unw_save_reg(uarr, ucnt, x0, off);
			}
			k += 1;
		}
	}
}

static void
me_winprologue(ME *e)
{
	uint64_t fs = e->frame + 16;
	uint64_t n = fs + (e->fn->vararg ? 64 : 0);
	UnwOp *uarr = win_seh ? e->pro_ops : 0;
	int *ucnt = win_seh ? &e->n_pro_ops : 0;

	if (n >= 4096)
		me_winprobe(n, uarr, ucnt);
	if (e->fn->vararg) {
		enc_sub_imm(1, 31u, 31u, 64u);
		unw_alloc(uarr, ucnt, 64u);
	}
	if (fs <= 504) {
		enc_stp_pre(29, 30, 31, -(int64_t)fs);
		unw_save_fplr_x(uarr, ucnt, fs);
	} else {
		me_winspadj(0, e->frame, uarr, ucnt);
		enc_stp_pre(29, 30, 31, -16);
		unw_save_fplr_x(uarr, ucnt, 16u);
	}
	me_wincsave(e, 0, uarr, ucnt);
	enc_mov_reg(1, FP, SP);
	unw_set_fp(uarr, ucnt);
	if (e->fn->vararg) {
		if (fs <= 4095) {
			enc_add_imm(1, 16u, 29u, fs);
		} else {
			enc_movz(1, 16u, (uint16_t)(fs & 0xffffu), 0);
			if (fs >> 16)
				enc_movk(1, 16u, (uint16_t)((fs >> 16) & 0xffffu), 1);
			emit_u32(0x8b1003b0u); /* add x16, x29, x16 */
		}
		for (uint32_t k = 0; k < 8; k += 2)
			emit_u32(0xa9000000u | (k << 15) | ((k + 1u) << 10) | (16u << 5) | k);
	}
}

static void
me_winepilogue(ME *e)
{
	if (win_seh) {
		if (e->n_epi_starts == e->cap_epi_starts) {
			e->cap_epi_starts = e->cap_epi_starts ? e->cap_epi_starts * 2 : 8;
			e->epi_starts = realloc(e->epi_starts, e->cap_epi_starts * sizeof *e->epi_starts);
			if (!e->epi_starts)
				die("out of memory");
		}
		e->epi_starts[e->n_epi_starts++] = text_pos();
	}
	UnwOp *uarr = (win_seh && !e->have_epi_ops) ? e->epi_ops : 0;
	int *ucnt = (win_seh && !e->have_epi_ops) ? &e->n_epi_ops : 0;
	uint64_t fs = e->frame + 16;

	if (e->fn->dynalloc) {
		enc_mov_reg(1, SP, FP);
		unw_set_fp(uarr, ucnt);
	}
	me_wincsave(e, 1, uarr, ucnt);
	if (fs <= 504) {
		enc_ldp_post(29, 30, 31, (int64_t)fs);
		unw_save_fplr_x(uarr, ucnt, fs);
	} else {
		enc_ldp_post(29, 30, 31, 16);
		unw_save_fplr_x(uarr, ucnt, 16u);
		me_winspadj(1, e->frame, uarr, ucnt);
	}
	if (e->fn->vararg) {
		enc_add_imm(1, 31u, 31u, 64u);
		unw_alloc(uarr, ucnt, 64u);
	}
	if (win_seh)
		e->have_epi_ops = 1;
	emit_u32(0xd65f03c0u); /* ret */
}

static void
coff_emit_fn_seh(ME *e, int text_sec)
{
	const uint64_t max_frag = 0x3ffffULL * 4ULL; /* 1,048,572 bytes (18-bit FunctionLength * 4) */
	uint64_t fn_size = sec_size(&M.secs[text_sec]);
	assert((fn_size & 3ULL) == 0);
	/* Each epilogue emits n_epi_ops instructions plus trailing `ret`. */
	uint64_t epi_bytes = (uint64_t)(e->n_epi_ops + 1) * 4ULL;

	uint8_t tsel = M.secs[text_sec].coff_comdat_sel;
	int is_comdat = (tsel == IMAGE_COMDAT_SELECT_NODUPLICATES || tsel == IMAGE_COMDAT_SELECT_ANY);
	uint32_t aux_flags = IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ
		| (is_comdat ? IMAGE_SCN_LNK_COMDAT : 0u);
	int xdata_sec = add_sec("", ".xdata", aux_flags, 2, 0);
	int pdata_sec = add_sec("", ".pdata", aux_flags, 2, 0);
	if (is_comdat) {
		M.secs[xdata_sec].coff_comdat_sel = IMAGE_COMDAT_SELECT_ASSOCIATIVE;
		M.secs[xdata_sec].coff_assoc_sec = text_sec;
		M.secs[pdata_sec].coff_comdat_sel = IMAGE_COMDAT_SELECT_ASSOCIATIVE;
		M.secs[pdata_sec].coff_assoc_sec = text_sec;
	}

	uint64_t fstart = 0;
	while (fstart < fn_size) {
		uint64_t fend = fstart + max_frag;
		if (fend > fn_size)
			fend = fn_size;
		/* Never split a fragment in the middle of an epilogue sequence. */
		for (size_t k = 0; k < e->n_epi_starts; k++) {
			uint64_t es = e->epi_starts[k];
			if (es >= fstart && es < fend && es + epi_bytes > fend) {
				assert(es > fstart);
				fend = es;
			}
		}

		uint32_t flen_w = (uint32_t)((fend - fstart) / 4ULL);
		size_t frag_epi_first = e->n_epi_starts;
		uint32_t frag_nep = 0;
		for (size_t k = 0; k < e->n_epi_starts; k++) {
			uint64_t es = e->epi_starts[k];
			if (es >= fstart && es < fend) {
				if (frag_nep == 0)
					frag_epi_first = k;
				frag_nep++;
			}
		}

		Buf codes = { 0 };
		if (fstart > 0)
			buf_put_u8(&codes, 0xe5u); /* end_c: phantom prologue for split fragment */
		for (int k = e->n_pro_ops - 1; k >= 0; k--)
			buf_put(&codes, e->pro_ops[k].bytes, e->pro_ops[k].len);
		buf_put_u8(&codes, 0xe4u); /* end */

		uint32_t ep_code_idx = 0;
		if (frag_nep > 0) {
			ep_code_idx = (uint32_t)codes.len;
			if (ep_code_idx > 1023u)
				die("coff: epilogue code index overflow in %s", e->fn->name);
			for (int k = 0; k < e->n_epi_ops; k++)
				buf_put(&codes, e->epi_ops[k].bytes, e->epi_ops[k].len);
			buf_put_u8(&codes, 0xe4u); /* end */
		}
		while (codes.len & 3u)
			buf_put_u8(&codes, 0xe3u); /* nop padding */

		uint32_t ncw = (uint32_t)(codes.len / 4u);
		uint32_t xoff = (uint32_t)M.secs[xdata_sec].buf.len;
		if (frag_nep <= 31u && ncw <= 31u) {
			buf_put_u32(&M.secs[xdata_sec].buf, flen_w | (frag_nep << 22) | (ncw << 27));
		} else {
			if (frag_nep > 0xffffu || ncw > 0xffu)
				die("coff: ARM64 .xdata metadata overflow in %s", e->fn->name);
			buf_put_u32(&M.secs[xdata_sec].buf, flen_w);
			buf_put_u32(&M.secs[xdata_sec].buf, (frag_nep & 0xffffu) | ((ncw & 0xffu) << 16));
		}
		for (uint32_t k = 0; k < frag_nep; k++) {
			uint32_t estart_w = (uint32_t)((e->epi_starts[frag_epi_first + k] - fstart) / 4ULL);
			buf_put_u32(&M.secs[xdata_sec].buf, estart_w | (ep_code_idx << 22));
		}
		buf_put(&M.secs[xdata_sec].buf, codes.data, codes.len);
		free(codes.data);

		uint32_t poff = (uint32_t)M.secs[pdata_sec].buf.len;
		buf_put_u32(&M.secs[pdata_sec].buf, (uint32_t)fstart);
		buf_put_u32(&M.secs[pdata_sec].buf, xoff);
		sec_add_reloc(pdata_sec, (int32_t)poff, (uint32_t)text_sec, 0, 2, 0, IMAGE_REL_ARM64_ADDR32NB);
		sec_add_reloc(pdata_sec, (int32_t)(poff + 4u), (uint32_t)xdata_sec, 0, 2, 0, IMAGE_REL_ARM64_ADDR32NB);

		fstart = fend;
	}
}

static void
me_emit_jtbl_dispatch(Blk *b, ME *e, int is_owner)
{
	uint32_t idx;
	if (rtype(b->jmp.arg) == RSlot) {
		Ins li = { .op = Oload, .cls = Kw, .to = TMP(IP0), .arg = { b->jmp.arg, R } };
		me_emitins(&li, e);
		idx = greg(IP0);
	} else {
		assert(isreg(b->jmp.arg));
		idx = greg(b->jmp.arg.val);
	}
	if (!qbe_jtbl_bounds_proven(b, e->fn)) {
		if (b->njtbl <= 4095) {
			/* cmp w<idx>, #njtbl (subs wzr, w<idx>, #njtbl) */
			emit_u32(0x7100001fu | (b->njtbl << 10) | (idx << 5));
		} else if (b->njtbl <= 65535) {
			enc_movz(0, 17, (uint16_t)b->njtbl, 0);
			/* cmp w<idx>, w17 (subs wzr, w<idx>, w17) */
			emit_u32(0x6b11001fu | (idx << 5));
		} else {
			enc_movz(0, 17, (uint16_t)(b->njtbl & 0xffffu), 0);
			enc_movk(0, 17, (uint16_t)(b->njtbl >> 16), 1);
			emit_u32(0x6b11001fu | (idx << 5));
		}
		/* b.hs <s1> (cond 0x2 = CS/HS) */
		me_condbr(e, 0x54000002u, b->s1->id);
	}
	if (is_owner) {
		/* adr x17, .+16 */
		emit_u32(0x10000091u);
	} else {
		me_add_adrfixup(e, text_pos(), b->jtbl_owner ? b->jtbl_owner->id : b->id);
		emit_u32(0x10000011u); /* adr x17, placeholder */
	}
	/* ldrsw x16, [x17, w<idx>, uxtw #2] */
	emit_u32(0xb8a05a30u | (idx << 16));
	/* add x17, x17, x16 */
	emit_u32(0x8b100231u);
	/* br x17 */
	emit_u32(0xd61f0220u);
}

/* Restore the callee-saved registers and pop the frame (no ret). */
static void
me_epilogue(ME *e)
{
	if (e->frameless)
		return;
	int rs = (int)((e->frame - e->padding) / 4);
	{
		int saved[NCLR], nsaved = 0;
		for (int *r = arm64_rclob; *r >= 0; r++)
			if (e->fn->reg & BIT(*r))
				saved[nsaved++] = *r;
		for (int k = 0; k < nsaved; ) {
			int r0 = saved[k];
			if (k + 1 < nsaved && (r0 >= V0) == (saved[k + 1] >= V0)) {
				int r1 = saved[k + 1];
				int s1 = rs - 4;
				uint64_t lo = me_slot(SLOT(s1), e);
				if ((lo & 7) == 0 && lo <= 504) {
					uint32_t imm7 = (uint32_t)(lo / 8) & 0x7fu;
					if (r0 >= V0)
						emit_u32(0x6d400000u | (imm7 << 15) | (freg(r0) << 10) | (29u << 5) | freg(r1));
					else
						emit_u32(0xa9400000u | (imm7 << 15) | (greg(r0) << 10) | (29u << 5) | greg(r1));
					rs = s1;
					k += 2;
					continue;
				}
			}
			rs -= 2;
			Ins ins = { .op = Oload, .cls = r0 >= V0 ? Kd : Kl, .to = TMP(r0), .arg = { SLOT(rs), R } };
			me_emitins(&ins, e);
			k++;
		}
	}
	if (e->fn->dynalloc)
		enc_mov_reg(1, SP, FP);
	uint64_t o = e->frame + 16;
	if (e->fn->vararg && M.obj_fmt == OBJ_ELF)
		o += 192;
	if (o <= 504) {
		enc_ldp_post(29, 30, 31, (int64_t)o);
	} else if (o - 16 <= 4095) {
		enc_ldp_post(29, 30, 31, 16);
		enc_add_imm(1, 31, 31, o - 16);
	} else if (o - 16 <= 65535) {
		enc_ldp_post(29, 30, 31, 16);
		enc_movz(1, 16, (uint16_t)(o - 16), 0);
		enc_add_reg(1, SP, SP, IP0);
	} else {
		enc_ldp_post(29, 30, 31, 16);
		enc_movz(1, 16, (uint16_t)((o - 16) & 0xffffu), 0);
		enc_movk(1, 16, (uint16_t)(((o - 16) >> 16) & 0xffffu), 1);
		enc_add_reg(1, SP, SP, IP0);
	}
}

/* The tail calls of fn (qbe_tailplan) for M.obj_fmt, once for all the
 * passes arm64_macho_fn1 makes over it (Windows keeps every call). */
static void
me_tailplan(Fn *fn, TailPlan *tp)
{
	ME e;
	TailCost tc;

	memset(tp, 0, sizeof *tp);
	if (M.obj_fmt == OBJ_COFF)
		return;
	memset(&e, 0, sizeof e);
	e.fn = fn;
	me_framelayout(&e);
	arm64_tailcost(fn, e.frame, &tc);
	qbe_tailplan(fn, tp, &tc);
}

/* bl / b (op) to a symbol by name, with its 26-bit branch relocation. */
static void
me_branch_sym(char *name, uint32_t op, uint32_t rtype)
{
	if (M.layout_only) {
		emit_u32(0);
		return;
	}
	uint32_t sym = sym_ref_qbe(name, "");
	uint32_t pc = text_pos();
	emit_u32(op);
	sec_add_reloc(M.cur_text_sec, (int32_t)pc, sym, 1, 2, 1, rtype);
}

static int
arm64_macho_fn1(Fn *fn, int far, uint64_t *gpr_out, uchar *tbzp, const TailPlan *tp)
{
	ME e;
	memset(&e, 0, sizeof e);
	e.fn = fn;
	e.far = far;

	me_framelayout(&e);
	if (M.obj_fmt == OBJ_COFF) {
		me_winprologue(&e);
	} else {
		e.frameless = arm64_frameless(fn, e.frame, tp);
		/* hint #34 (bti c): ELF only, Apple platforms never enforce BTI */
		if (M.obj_fmt == OBJ_ELF)
			emit_u32(0xd503245fu);
	}
	if (M.obj_fmt != OBJ_COFF && !e.frameless) {
		if (e.fn->vararg && M.obj_fmt == OBJ_ELF) {
			for (int n = 7; n >= 0; n--)
				emit_u32(0x3c9f0fe0u | (uint32_t)n); /* str qN, [sp, #-16]! */
			for (int n = 7; n >= 0; n -= 2)
				enc_stp_pre((uint32_t)(n - 1), (uint32_t)n, 31, -16); /* stp x(n-1), xN, [sp, #-16]! */
		}

		if (e.frame + 16 <= 512) {
			enc_stp_pre(29, 30, 31, -(int64_t)(e.frame + 16));
		} else if (e.frame <= 4095) {
			enc_sub_imm(1, 31, 31, e.frame);
			enc_stp_pre(29, 30, 31, -16);
		} else if (e.frame <= 65535) {
			enc_movz(1, 16, (uint16_t)e.frame, 0);
			enc_sub_reg(1, SP, SP, IP0);
			enc_stp_pre(29, 30, 31, -16);
		} else {
			enc_movz(1, 16, (uint16_t)(e.frame & 0xffffu), 0);
			enc_movk(1, 16, (uint16_t)((e.frame >> 16) & 0xffffu), 1);
			enc_sub_reg(1, SP, SP, IP0);
			enc_stp_pre(29, 30, 31, -16);
		}
		enc_mov_reg(1, FP, SP);

		int s = (int)((e.frame - e.padding) / 4);
		int saved[NCLR], nsaved = 0;
		for (int *r = arm64_rclob; *r >= 0; r++)
			if (fn->reg & BIT(*r))
				saved[nsaved++] = *r;
		for (int k = 0; k < nsaved; ) {
			int r0 = saved[k];
			if (k + 1 < nsaved && (r0 >= V0) == (saved[k + 1] >= V0)) {
				int r1 = saved[k + 1];
				int s1 = s - 4;
				uint64_t lo = me_slot(SLOT(s1), &e);
				if ((lo & 7) == 0 && lo <= 504) {
					uint32_t imm7 = (uint32_t)(lo / 8) & 0x7fu;
					if (r0 >= V0)
						emit_u32(0x6d000000u | (imm7 << 15) | (freg(r0) << 10) | (29u << 5) | freg(r1));
					else
						emit_u32(0xa9000000u | (imm7 << 15) | (greg(r0) << 10) | (29u << 5) | greg(r1));
					s = s1;
					k += 2;
					continue;
				}
			}
			s -= 2;
			Ins ins = { .op = r0 >= V0 ? Ostored : Ostorel, .cls = Kw, .to = R, .arg = { TMP(r0), SLOT(s) } };
			me_emitins(&ins, &e);
			k++;
		}
	}

	uint32_t *blk_off = emalloc((size_t)(fn->nblk + 1) * sizeof *blk_off);
	uint32_t *jtbl_base = calloc((size_t)(fn->nblk + 1), sizeof *jtbl_base);
	uint8_t *jtbl_has_base = calloc((size_t)(fn->nblk + 1), sizeof *jtbl_has_base);
	if (!jtbl_base || !jtbl_has_base)
		die("out of memory");

	Ins *carry = 0;
	for (Blk *b = fn->start; b; b = b->link) {
		uint64_t live_out = gpr_out[b->id];
		Ins *cbz_ins = me_can_fuse_cbz(b, fn);
		Ins *flag_ins = me_can_fuse_flag_cbz(b, cbz_ins, live_out);
		uint tbz_bit = 0;
		int tbz = 0;
		int last_w32 = -1;
		if (!cbz_ins && !far && tbzp && tbzp[b->id]) {
			/* the bit test goes into the branch like cbz's compare */
			cbz_ins = arm64_tbz_ins(b, fn, &tbz_bit);
			tbz = cbz_ins != 0;
		}
		Ins *tail = tp->tc ? tp->tc[b->id] : 0;
		/* a move carried in from the block falling into this one */
		Ins *mov64 = b->npred > 1 ? 0 : carry, *rccall = 0;
		char rcstub[24], tailstub[24];
		tailstub[0] = 0;
		carry = 0;
		blk_off[b->id] = text_pos();
		if (tp->dead && tp->dead[b->id])
			continue; /* empty return block only tail calls led to */
		for (Ins *i = b->ins; i != &b->ins[b->nins]; i++) {
			if (i == cbz_ins || i == flag_ins || i == tail) {
				last_w32 = -1;
				continue;
			}
			if (i == rccall) {
				/* the call whose argument move went: its register's stub */
				me_branch_sym(rcstub, 0x94000000u,
					M.obj_fmt == OBJ_COFF ? IMAGE_REL_ARM64_BRANCH26 :
					M.obj_fmt == OBJ_ELF ? R_AARCH64_CALL26 : ARM64_RELOC_BRANCH26);
				last_w32 = -1;
				rccall = 0;
				continue;
			}
			if (arm64_moveback(b->ins, i, mov64)) {
				last_w32 = me_w32_def_reg(i, last_w32);
				continue;
			}
			{
				Ins *rc = arm64_rcstub(fn, i, &b->ins[b->nins], tail,
					e.frameless, rcstub);
				if (rc) {
					if (rc == tail)
						strcpy(tailstub, rcstub);
					else
						rccall = rc;
					last_w32 = me_w32_def_reg(i, last_w32);
					continue;
				}
			}
			if (i->op == Oextuw && req(i->to, i->arg[0])
			&& isreg(i->to) && i->to.val == last_w32)
				continue;
			ArmPageoffLs pl;
			if (i->op == Ocopy && i + 1 < &b->ins[b->nins]
			&& i + 1 != cbz_ins && i + 1 != flag_ins && i + 1 != tail && i + 1 != rccall
			&& arm64_pageoff_ls(fn, i, i+1, &b->ins[b->nins], live_out, &pl)) {
				me_loadaddr(pl.con, pl.base_r, &pl);
				if (last_w32 == i->to.val)
					last_w32 = -1;
				last_w32 = me_w32_def_reg(i+1, last_w32);
				i++;
				continue;
			}
			if (i + 1 < &b->ins[b->nins] && i + 1 != cbz_ins && i + 1 != flag_ins
			&& i->op == Omul && KBASE(i->cls) == 0
			&& isreg(i->to) && isreg(i->arg[0]) && isreg(i->arg[1])) {
				Ins *i1 = i + 1;
				if (i1->cls == i->cls && isreg(i1->to)
				&& (req(i1->to, i->to) || me_reg_dead_after(fn, i1 + 1, &b->ins[b->nins], i->to, live_out))) {
					uint32_t sf = (i->cls == Kl) ? 1u : 0u;
					if (i1->op == Osub && isreg(i1->arg[0])
					&& req(i1->arg[1], i->to) && !req(i1->arg[0], i->to)) {
						/* msub rd, rn, rm, ra */
						emit_u32(0x1b008000u | (sf << 31)
							| (greg(i->arg[1].val) << 16)
							| (greg(i1->arg[0].val) << 10)
							| (greg(i->arg[0].val) << 5)
							| greg(i1->to.val));
						if (last_w32 == i->to.val)
							last_w32 = -1;
						last_w32 = me_w32_def_reg(i1, last_w32);
						i++;
						continue;
					}
					if (i1->op == Oadd
					&& ((isreg(i1->arg[0]) && req(i1->arg[1], i->to) && !req(i1->arg[0], i->to))
					 || (isreg(i1->arg[1]) && req(i1->arg[0], i->to) && !req(i1->arg[1], i->to)))) {
						Ref ra = req(i1->arg[1], i->to) ? i1->arg[0] : i1->arg[1];
						/* madd rd, rn, rm, ra */
						emit_u32(0x1b000000u | (sf << 31)
							| (greg(i->arg[1].val) << 16)
							| (greg(ra.val) << 10)
							| (greg(i->arg[0].val) << 5)
							| greg(i1->to.val));
						if (last_w32 == i->to.val)
							last_w32 = -1;
						last_w32 = me_w32_def_reg(i1, last_w32);
						i++;
						continue;
					}
				}
			}
			if (i + 1 < &b->ins[b->nins] && i + 1 != cbz_ins && i + 1 != flag_ins
			&& (i->op == Oshl || i->op == Oshr || i->op == Osar || i->op == Oror) && KBASE(i->cls) == 0
			&& isreg(i->to) && isreg(i->arg[0]) && i->arg[0].val != SP
			&& rtype(i->arg[1]) == RCon) {
				Con *sc = &fn->con[i->arg[1].val];
				if (sc->type == CBits) {
					uint32_t maxsh = (i->cls == Kl) ? 63u : 31u;
					uint32_t sh = (uint32_t)sc->bits.i & maxsh;
					uint32_t sh_type = (i->op == Oshl) ? 0u : (i->op == Oshr ? 1u : i->op == Osar ? 2u : 3u);
					Ins *i1 = i + 1;
					if (sh >= 1 && i1->cls == i->cls && isreg(i1->to) && i1->to.val != SP
					&& (req(i1->to, i->to) || me_reg_dead_after(fn, i1 + 1, &b->ins[b->nins], i->to, live_out))) {
						uint32_t sf = (i->cls == Kl) ? 1u : 0u;
						uint32_t base =
							i1->op == Oadd && i->op != Oror ? 0x0b000000u :
							i1->op == Osub && i->op != Oror ? 0x4b000000u :
							i1->op == Oand ? 0x0a000000u :
							i1->op == Oor ? 0x2a000000u :
							i1->op == Oxor ? 0x4a000000u : 0;
						Ref ra_ref = req(i1->arg[1], i->to) ? i1->arg[0]
							: i1->op != Osub && req(i1->arg[0], i->to) ? i1->arg[1] : R;
						if (base && isreg(ra_ref)
						&& ra_ref.val != SP && !req(ra_ref, i->to)) {
							emit_u32(base | (sf << 31)
								| (sh_type << 22)
								| (greg(i->arg[0].val) << 16)
								| (sh << 10)
								| (greg(ra_ref.val) << 5)
								| greg(i1->to.val));
							if (last_w32 == i->to.val)
								last_w32 = -1;
							last_w32 = me_w32_def_reg(i1, last_w32);
							i++;
							continue;
						}
					}
				}
			}
			ArmSlotPair pair;
			if (i+1 < b->ins+b->nins && i+1 != cbz_ins && i+1 != flag_ins
			&& arm64_slotpair(i, e.padding, &pair)) {
				uint32_t w = (pair.cls == Kl || pair.cls == Kd) ? 8 : 4;
				uint32_t op = pair.cls == Kl ? 0xa9000000u
					: pair.cls == Kw ? 0x29000000u
					: pair.cls == Kd ? 0x6d000000u
					: 0x2d000000u;
				uint32_t rlo = KBASE(pair.cls) ? freg(pair.lo)
					: (pair.lo < 0 ? 31u : greg(pair.lo));
				uint32_t rhi = KBASE(pair.cls) ? freg(pair.hi)
					: (pair.hi < 0 ? 31u : greg(pair.hi));
				assert(pair.offset == me_slot(pair.slot, &e));
				emit_u32(op | ((uint32_t)pair.load << 22) | ((pair.offset/w) << 15)
					| (rhi << 10) | (29u << 5) | rlo);
				last_w32 = -1;
				i++;
				continue;
			}
			/* Pair adjacent 64-bit or 32-bit loads/stores into ldp/stp */
			if (i + 1 < &b->ins[b->nins] && i + 1 != cbz_ins && i + 1 != flag_ins) {
				Ins *i1 = i + 1;
				int b0, b1;
				int64_t o0, o1;
				int c0 = i->op == Oloaduw ? Kw : (i->op == Oload ? i->cls : -1);
				int c1 = i1->op == Oloaduw ? Kw : (i1->op == Oload ? i1->cls : -1);
				if (c0 >= 0 && c0 == c1
				&& (c0 == Kl || c0 == Kd || c0 == Kw || c0 == Ks)
				&& isreg(i->to) && isreg(i1->to)
				&& i->to.val != SP && i1->to.val != SP
				&& i->to.val != i1->to.val
				&& me_mem_base_off(i->arg[0], fn, &b0, &o0)
				&& me_mem_base_off(i1->arg[0], fn, &b1, &o1)
				&& b0 == b1 && i->to.val != b0) {
					int64_t step = (c0 == Kl || c0 == Kd) ? 8 : 4;
					int64_t mino = (step == 8) ? -512 : -256;
					int64_t maxo = (step == 8) ? 504 : 252;
					int asc = (o0 >= mino && o0 <= maxo && o1 == o0 + step);
					int desc = (o1 >= mino && o1 <= maxo && o0 == o1 + step);
					if (asc || desc) {
						int64_t lo_off = desc ? o1 : o0;
						if ((lo_off & (step - 1)) == 0) {
							int r_lo = desc ? i1->to.val : i->to.val;
							int r_hi = desc ? i->to.val : i1->to.val;
							uint32_t imm7 = (uint32_t)(lo_off / step) & 0x7fu;
							if (c0 == Kl)
								emit_u32(0xa9400000u | (imm7 << 15)
									| (greg(r_hi) << 10)
									| (greg(b0) << 5)
									| greg(r_lo));
							else if (c0 == Kw)
								emit_u32(0x29400000u | (imm7 << 15)
									| (greg(r_hi) << 10)
									| (greg(b0) << 5)
									| greg(r_lo));
							else if (c0 == Kd)
								emit_u32(0x6d400000u | (imm7 << 15)
									| (freg(r_hi) << 10)
									| (greg(b0) << 5)
									| freg(r_lo));
							else
								emit_u32(0x2d400000u | (imm7 << 15)
									| (freg(r_hi) << 10)
									| (greg(b0) << 5)
									| freg(r_lo));
							if (last_w32 == i->to.val || last_w32 == i1->to.val)
								last_w32 = -1;
							i++;
							continue;
						}
					}
				}
				if ((i->op == Ostorel || i->op == Ostored || i->op == Ostorew || i->op == Ostores)
				&& i1->op == i->op
				&& me_mem_base_off(i->arg[1], fn, &b0, &o0)
				&& me_mem_base_off(i1->arg[1], fn, &b1, &o1)
				&& b0 == b1) {
					int is_int = (i->op == Ostorel || i->op == Ostorew);
					int r0 = -2, r1 = -2;
					if (isreg(i->arg[0]) && i->arg[0].val != SP)
						r0 = i->arg[0].val;
					else if (is_int && rtype(i->arg[0]) == RCon && req(i->arg[0], CON_Z))
						r0 = -1;
					if (isreg(i1->arg[0]) && i1->arg[0].val != SP)
						r1 = i1->arg[0].val;
					else if (is_int && rtype(i1->arg[0]) == RCon && req(i1->arg[0], CON_Z))
						r1 = -1;
					if (r0 != -2 && r1 != -2) {
						int64_t step = (i->op == Ostorel || i->op == Ostored) ? 8 : 4;
						int64_t mino = (step == 8) ? -512 : -256;
						int64_t maxo = (step == 8) ? 504 : 252;
						int asc = (o0 >= mino && o0 <= maxo && o1 == o0 + step);
						int desc = (o1 >= mino && o1 <= maxo && o0 == o1 + step);
						if (asc || desc) {
							int64_t lo_off = desc ? o1 : o0;
							if ((lo_off & (step - 1)) == 0) {
								int r_lo = desc ? r1 : r0;
								int r_hi = desc ? r0 : r1;
								uint32_t imm7 = (uint32_t)(lo_off / step) & 0x7fu;
								if (i->op == Ostorel)
									emit_u32(0xa9000000u | (imm7 << 15)
										| ((r_hi < 0 ? 31u : greg(r_hi)) << 10)
										| (greg(b0) << 5)
										| (r_lo < 0 ? 31u : greg(r_lo)));
								else if (i->op == Ostorew)
									emit_u32(0x29000000u | (imm7 << 15)
										| ((r_hi < 0 ? 31u : greg(r_hi)) << 10)
										| (greg(b0) << 5)
										| (r_lo < 0 ? 31u : greg(r_lo)));
								else if (i->op == Ostored)
									emit_u32(0x6d000000u | (imm7 << 15)
										| (freg(r_hi) << 10)
										| (greg(b0) << 5)
										| freg(r_lo));
								else
									emit_u32(0x2d000000u | (imm7 << 15)
										| (freg(r_hi) << 10)
										| (greg(b0) << 5)
										| freg(r_lo));
								i++;
								continue;
							}
						}
					}
				}
			}
			if (i + 2 < &b->ins[b->nins] && i + 1 != cbz_ins && i + 2 != cbz_ins
			&& i + 1 != flag_ins && i + 2 != flag_ins
			&& i->op == Oadd && KBASE(i->cls) == 0
			&& isreg(i->to) && i->to.val != SP) {
				Ref ra = R;
				int is_inc1 = 0;
				if (isreg(i->arg[0]) && i->arg[0].val != SP && !req(i->arg[0], i->to)
				&& rtype(i->arg[1]) == RCon) {
					Con *ac = &fn->con[i->arg[1].val];
					if (ac->type == CBits && ac->bits.i == 1) {
						ra = i->arg[0];
						is_inc1 = 1;
					}
				} else if (isreg(i->arg[1]) && i->arg[1].val != SP && !req(i->arg[1], i->to)
				&& rtype(i->arg[0]) == RCon) {
					Con *ac = &fn->con[i->arg[0].val];
					if (ac->type == CBits && ac->bits.i == 1) {
						ra = i->arg[1];
						is_inc1 = 1;
					}
				}
				if (is_inc1) {
					Ins *i1 = i + 1;
					Ins *i2 = i + 2;
					if ((i1->op == Oacmp || i1->op == Oacmn || i1->op == Oatst || i1->op == Oafcmp)
					&& !req(i1->arg[0], i->to) && !req(i1->arg[1], i->to)
					&& isxsel(i2->op) && i2->cls == i->cls && req(i2->to, ra)
					&& me_reg_dead_after(fn, i2 + 1, &b->ins[b->nins], i->to, live_out)) {
						int inv = -1;
						if (req(i2->arg[0], i->to) && req(i2->arg[1], ra))
							inv = 0;
						else if (req(i2->arg[0], ra) && req(i2->arg[1], i->to))
							inv = 1;
						if (inv >= 0) {
							uint32_t sf = (i2->cls == Kl) ? 1u : 0u;
							uint32_t r = greg(ra.val);
							uint32_t cc = cmp_cc[(int)i2->op - Oxsel][0];
							uint32_t cond = inv == 0 ? ((cc ^ 1u) & 0xfu) : (cc & 0xfu);
							Ins tmp1 = *i1;
							me_emitins(&tmp1, &e);
							/* csinc rd, ra, ra, cond (alias: cinc rd, ra, inv(cond)) */
							emit_u32(0x1a800400u | (sf << 31) | (r << 16) | (cond << 12) | (r << 5) | r);
							if (last_w32 == i->to.val)
								last_w32 = -1;
							last_w32 = me_w32_def_reg(i2, last_w32);
							i += 2;
							continue;
						}
					}
				}
			}
			int next_w32 = me_w32_def_reg(i, last_w32);
			Ins tmp = *i;
			me_emitins(&tmp, &e);
			last_w32 = next_w32;
			if (i->op != Onop && i->op != Odbgloc)
				mov64 = arm64_gpcopy(i) ? i : 0;
		}

		if (tail) {
			/* direct tail call: pop the frame, then jump */
			me_epilogue(&e);
			me_branch_sym(tailstub[0] ? tailstub : str(fn->con[tail->arg[0].val].sym.id),
				0x14000000u, /* b sym */
				M.obj_fmt == OBJ_ELF ? R_AARCH64_JUMP26 : ARM64_RELOC_BRANCH26);
			continue;
		}
		switch (b->jmp.type) {
		case Jhlt:
			emit_u32(0xd4207d00u); /* brk #1000 */
			break;
		case Jret0: {
			if (M.obj_fmt == OBJ_COFF) {
				me_winepilogue(&e);
				break;
			}
			me_epilogue(&e);
			emit_u32(0xd65f03c0u); /* ret */
			break;
		}
		case Jjmp: {
			Blk *ht = !far ? qbe_threaded_jtbl_target(b, fn) : 0;
			if (ht) {
				for (uint hn = 0; hn < ht->nins; hn++) {
					if (ht->ins[hn].op == Onop || ht->ins[hn].op == Odbgloc)
						continue;
					Ins tmp = ht->ins[hn];
					me_emitins(&tmp, &e);
				}
				me_emit_jtbl_dispatch(ht, &e, 0);
				break;
			}
			if (b->s1 != b->link) {
				me_add_fixup(&e, text_pos(), b->s1->id, 0x14000000u, 26);
				emit_u32(0x14000000u); /* b placeholder */
			} else
				carry = arm64_lastcopy(b->ins, &b->ins[b->nins], mov64);
			break;
		}
		case Jjtbl: {
			int is_owner = !b->jtbl_owner || far;
			me_emit_jtbl_dispatch(b, &e, is_owner);
			if (is_owner) {
				uint32_t tbl_base = text_pos();
				jtbl_base[b->id] = tbl_base;
				jtbl_has_base[b->id] = 1;
				if (M.obj_fmt == OBJ_ELF && !M.layout_only) {
					Sec *ts = &M.secs[M.cur_text_sec];
					if (ts->n_elf_maps + 2 > ts->cap_elf_maps) {
						ts->cap_elf_maps = ts->cap_elf_maps ? ts->cap_elf_maps * 2 : 8;
						if (ts->cap_elf_maps < ts->n_elf_maps + 2)
							ts->cap_elf_maps = ts->n_elf_maps + 2;
						ts->elf_maps = realloc(ts->elf_maps, ts->cap_elf_maps * sizeof *ts->elf_maps);
						if (!ts->elf_maps)
							die("out of memory");
					}
					ts->elf_maps[ts->n_elf_maps++] = (ElfMapSym){ tbl_base, 1 };
				}
				for (uint32_t jk = 0; jk < b->njtbl; jk++) {
					me_add_jtfixup(&e, text_pos(), tbl_base, b->jtbl[jk]->id);
					emit_u32(0);
				}
				if (M.obj_fmt == OBJ_ELF && !M.layout_only) {
					Sec *ts = &M.secs[M.cur_text_sec];
					ts->elf_maps[ts->n_elf_maps++] = (ElfMapSym){ text_pos(), 0 };
				}
			}
			break;
		}
		default: {
			int c = b->jmp.type - Jjf;
			if (c < 0 || c >= NCmp)
				die("macho: unhandled jump %d", b->jmp.type);
			Blk *s1 = b->s1, *s2 = b->s2;
			int inv;
			if (b->link == s2) {
				Blk *t = s1;
				s1 = s2;
				s2 = t;
				inv = 0;
			} else {
				inv = 1;
			}
			if (flag_ins) {
				int fc = flag_ins->op - Oflag;
				int fn_inv = (c == Cieq) ? (inv ^ 1) : inv;
				uint32_t base = 0x54000000u | cmp_cc[fc][fn_inv];
				me_condbr(&e, base, s2->id);
			} else if (tbz) {
				/* tbz / tbnz Rt, #bit: b5 011011 op b40 imm14 Rt */
				uint32_t is_nz = (uint32_t)((c == Cine) ^ inv);
				uint32_t base = 0x36000000u | ((tbz_bit >> 5) << 31) | (is_nz << 24)
					| ((tbz_bit & 31u) << 19) | greg(cbz_ins->arg[0].val);
				me_add_fixup(&e, text_pos(), s2->id, base, 14);
				e.fixups[e.nfixups - 1].src_bid = b->id;
				emit_u32(base);
			} else if (cbz_ins) {
				int is_nz = (c == Cine) ^ inv;
				uint32_t sf = KWIDE(cbz_ins->cls) ? 1u : 0u;
				uint32_t rt = greg(cbz_ins->arg[0].val);
				uint32_t base = 0x34000000u | (sf << 31) | ((uint32_t)is_nz << 24) | rt;
				me_condbr(&e, base, s2->id);
			} else {
				uint32_t base = 0x54000000u | cmp_cc[c][inv];
				me_condbr(&e, base, s2->id);
			}
			if (s1 != b->link) {
				me_add_fixup(&e, text_pos(), s1->id, 0x14000000u, 26);
				emit_u32(0x14000000u); /* b placeholder */
			}
			break;
		}
		}
	}

	/* Check if any 19-bit conditional branch or 21-bit adr exceeds +-1MB
	 * (1: emit again far), then whether a tbz / tbnz exceeds +-32KB (2: emit
	 * again without the tbz of the blocks marked off in tbzp), before
	 * patching. */
	if (!far) {
		int redo = 0;
		for (size_t k = 0; k < e.nfixups && !redo; k++) {
			BrFixup *f = &e.fixups[k];
			if (f->imm == 19) {
				int64_t diff = ((int64_t)blk_off[f->target_bid] - (int64_t)f->pc_off) / 4;
				if (diff < -262144 || diff > 262143)
					redo = 1;
			}
		}
		for (size_t k = 0; k < e.nadrfixups && !redo; k++) {
			AdrFixup *af = &e.adrfixups[k];
			assert(jtbl_has_base[af->owner_bid]);
			int64_t diff = (int64_t)jtbl_base[af->owner_bid] - (int64_t)af->pc_off;
			if (diff < -1048576 || diff > 1048575)
				redo = 1;
		}
		for (size_t k = 0; tbzp && k < e.nfixups && redo != 1; k++) {
			BrFixup *f = &e.fixups[k];
			if (f->imm == 14) {
				int64_t diff = ((int64_t)blk_off[f->target_bid] - (int64_t)f->pc_off) / 4;
				if (diff < -8192 || diff > 8191) {
					tbzp[f->src_bid] = 0;
					redo = 2;
				}
			}
		}
		if (redo) {
			free(blk_off);
			free(jtbl_base);
			free(jtbl_has_base);
			free(e.fixups);
			free(e.jtfixups);
			free(e.adrfixups);
			free(e.epi_starts);
			return redo;
		}
	}

	/* Patch local branches */
	uint8_t *code = M.secs[M.cur_text_sec].buf.data;
	for (size_t k = 0; k < e.nfixups; k++) {
		BrFixup *f = &e.fixups[k];
		int64_t diff = ((int64_t)blk_off[f->target_bid] - (int64_t)f->pc_off) / 4;
		uint32_t insn;
		if (f->imm == 14) {
			if (diff < -8192 || diff > 8191)
				die("macho: bit test branch out of 32KB range in %s", fn->name);
			insn = f->base | (((uint32_t)diff & 0x3fffu) << 5);
		} else if (f->imm == 19) {
			if (diff < -262144 || diff > 262143)
				die("macho: conditional branch out of 1MB range in %s", fn->name);
			insn = f->base | (((uint32_t)diff & 0x7ffffu) << 5);
		} else {
			if (diff < -33554432 || diff > 33554431)
				die("macho: unconditional branch out of 128MB range in %s", fn->name);
			insn = f->base | ((uint32_t)diff & 0x03ffffffu);
		}
		code[f->pc_off + 0] = (uint8_t)(insn & 0xffu);
		code[f->pc_off + 1] = (uint8_t)((insn >> 8) & 0xffu);
		code[f->pc_off + 2] = (uint8_t)((insn >> 16) & 0xffu);
		code[f->pc_off + 3] = (uint8_t)((insn >> 24) & 0xffu);
	}

	/* Patch jump table entries */
	for (size_t k = 0; k < e.njtfixups; k++) {
		JtblFixup *jf = &e.jtfixups[k];
		int32_t rel = (int32_t)blk_off[jf->target_bid] - (int32_t)jf->tbl_base_off;
		uint32_t u = (uint32_t)rel;
		code[jf->entry_off + 0] = (uint8_t)(u & 0xffu);
		code[jf->entry_off + 1] = (uint8_t)((u >> 8) & 0xffu);
		code[jf->entry_off + 2] = (uint8_t)((u >> 16) & 0xffu);
		code[jf->entry_off + 3] = (uint8_t)((u >> 24) & 0xffu);
	}

	/* Patch threaded jtbl adr x17 instructions */
	for (size_t k = 0; k < e.nadrfixups; k++) {
		AdrFixup *af = &e.adrfixups[k];
		assert(jtbl_has_base[af->owner_bid]);
		int64_t diff = (int64_t)jtbl_base[af->owner_bid] - (int64_t)af->pc_off;
		if (diff < -1048576 || diff > 1048575)
			die("macho: threaded jtbl adr out of 1MB range in %s", fn->name);
		uint32_t imm = (uint32_t)diff;
		uint32_t insn = 0x10000011u | ((imm & 3u) << 29) | (((imm >> 2) & 0x7ffffu) << 5);
		code[af->pc_off + 0] = (uint8_t)(insn & 0xffu);
		code[af->pc_off + 1] = (uint8_t)((insn >> 8) & 0xffu);
		code[af->pc_off + 2] = (uint8_t)((insn >> 16) & 0xffu);
		code[af->pc_off + 3] = (uint8_t)((insn >> 24) & 0xffu);
	}

	if (M.obj_fmt == OBJ_COFF && win_seh)
		coff_emit_fn_seh(&e, M.cur_text_sec);

	free(blk_off);
	free(jtbl_base);
	free(jtbl_has_base);
	free(e.fixups);
	free(e.jtfixups);
	free(e.adrfixups);
	free(e.epi_starts);
	return 0;
}

/* Emit fn at the end of text section sec: near branches with the tbz plan
 * first, again without each tbz the layout puts out of reach until none is
 * (arm64_tbz_plan), then far branches without tbz when a conditional
 * branch does not reach. Returns nonzero when even far does not. */
static int
me_emit_fn(Fn *fn, uint64_t *gpr_out, int sec)
{
	size_t len0 = M.secs[sec].buf.len;
	size_t nrel0 = M.secs[sec].nrelocs;
	size_t nmaps0 = M.secs[sec].n_elf_maps;
	int r;
	uchar *tbzp = arm64_tbz_plan(fn);
	TailPlan tp;

	me_tailplan(fn, &tp);
	while ((r = arm64_macho_fn1(fn, 0, gpr_out, tbzp, &tp)) != 0) {
		M.secs[sec].buf.len = len0;
		M.secs[sec].nrelocs = nrel0;
		M.secs[sec].n_elf_maps = nmaps0;
		if (r == 1)
			return arm64_macho_fn1(fn, 1, gpr_out, 0, &tp);
	}
	return 0;
}

/* Text asm takes the branch decisions of me_emit_fn from the same passes,
 * layout only, into a private text section (symbol references need only
 * their size): the tbz of tbzp (may be 0) that stay, and whether fn is
 * emitted far (then with none). Not for Windows, whose layout-only pass is
 * not exact. */
int
arm64_macho_settle(Fn *fn, uint64_t *gpr_out, uchar *tbzp)
{
	Sec scratch = {0};
	int fmt0 = M.obj_fmt, r;
	TailPlan tp;

	assert(!M.secs);
	M.layout_only = 1;
	M.obj_fmt = T.apple ? OBJ_MACHO : OBJ_ELF;
	M.cur_text_sec = 0;
	M.secs = &scratch;
	me_tailplan(fn, &tp);
	while ((r = arm64_macho_fn1(fn, 0, gpr_out, tbzp, &tp)) == 2) {
		scratch.buf.len = 0;
		scratch.nrelocs = 0;
	}
	if (r && tbzp)
		memset(tbzp, 0, fn->nblk);
	M.secs = 0;
	M.layout_only = 0;
	M.obj_fmt = fmt0;
	free(scratch.buf.data);
	return r != 0;
}

void
arm64_macho_fn(Fn *fn)
{
	M.cur_text_sec = SEC_TEXT;
	sec_align(SEC_TEXT, 4);
	uint32_t sym = sym_define(fn->name, "", SEC_TEXT, sec_size(&M.secs[SEC_TEXT]), fn->lnk.export);
	if (fn->lnk.weak)
		M.syms[sym].is_weak = 1;
	uint64_t *gpr_out = me_compute_gpr_out(fn);

	if (me_emit_fn(fn, gpr_out, SEC_TEXT))
		die("macho: conditional branch out of range after far retry in %s", fn->name);
}

void
arm64_coff_fn(Fn *fn)
{
	uint32_t text_flags = IMAGE_SCN_CNT_CODE | IMAGE_SCN_MEM_EXECUTE | IMAGE_SCN_MEM_READ;
	int is_comdat = (fn->name[0] != '"' && fn->name[0] != '\0');
	int text_sec;
	if (is_comdat) {
		text_sec = add_sec("", ".text", text_flags | IMAGE_SCN_LNK_COMDAT, 2, 0);
		M.secs[text_sec].coff_comdat_sel = fn->lnk.weak
			? IMAGE_COMDAT_SELECT_ANY : IMAGE_COMDAT_SELECT_NODUPLICATES;
	} else {
		text_sec = add_sec("", ".text", text_flags, 2, 0);
	}
	uint32_t sym = sym_define(fn->name, "", text_sec, 0, fn->lnk.export);
	M.syms[sym].is_fn = 1;
	if (fn->lnk.weak)
		M.syms[sym].is_weak = 1;
	if (is_comdat)
		M.secs[text_sec].coff_comdat_sym = (int)sym;

	M.cur_text_sec = text_sec;
	uint64_t *gpr_out = me_compute_gpr_out(fn);
	if (me_emit_fn(fn, gpr_out, text_sec))
		die("coff: conditional branch out of range after far retry in %s", fn->name);
}

static int
elf_add_sec(const char *name, uint32_t sh_type, uint64_t sh_flags, uint32_t align_bytes, int is_nobits)
{
	int idx = add_sec("", "", 0, log2_align(align_bytes), is_nobits);
	size_t len = strlen(name);
	M.secs[idx].coff_name = emalloc(len + 1);
	memcpy(M.secs[idx].coff_name, name, len + 1);
	M.secs[idx].elf_sh_type = sh_type;
	M.secs[idx].elf_sh_flags = sh_flags;
	return idx;
}

static int
elf_find_or_add_custom_sec(const char *sec_str, const char *secf_str, uint32_t def_type, uint64_t def_flags, uint32_t def_align)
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
	for (size_t k = 0; k < M.nsecs; k++) {
		if (M.secs[k].coff_name && strcmp(M.secs[k].coff_name, nm) == 0) {
			free(nm);
			return (int)k;
		}
	}
	uint32_t sh_type = def_type;
	uint64_t sh_flags = def_flags;
	int is_nobits = (def_type == ELF64_SHT_NOBITS);
	if (secf_str) {
		sh_flags = 0;
		if (strchr(secf_str, 'a')) sh_flags |= ELF64_SHF_ALLOC;
		if (strchr(secf_str, 'w')) sh_flags |= ELF64_SHF_WRITE;
		if (strchr(secf_str, 'x')) sh_flags |= ELF64_SHF_EXECINSTR;
		if (strchr(secf_str, 'T')) sh_flags |= ELF64_SHF_TLS;
		if (strstr(secf_str, "nobits")) {
			sh_type = ELF64_SHT_NOBITS;
			is_nobits = 1;
		} else {
			sh_type = ELF64_SHT_PROGBITS;
			is_nobits = 0;
		}
	} else if (strncmp(nm, ".rodata", 7) == 0) {
		sh_type = ELF64_SHT_PROGBITS;
		sh_flags = ELF64_SHF_ALLOC;
		is_nobits = 0;
	} else if (strncmp(nm, ".bss", 4) == 0) {
		sh_type = ELF64_SHT_NOBITS;
		sh_flags = ELF64_SHF_ALLOC | ELF64_SHF_WRITE;
		is_nobits = 1;
	} else if (strncmp(nm, ".text", 5) == 0) {
		sh_type = ELF64_SHT_PROGBITS;
		sh_flags = ELF64_SHF_ALLOC | ELF64_SHF_EXECINSTR;
		is_nobits = 0;
	}
	int idx = elf_add_sec(nm, sh_type, sh_flags, def_align, is_nobits);
	free(nm);
	return idx;
}

void
arm64_elf_fn(Fn *fn)
{
	int is_named = (fn->name[0] != '"' && fn->name[0] != '\0');
	uint32_t al = fn->lnk.align > 4 ? (uint32_t)fn->lnk.align : 4u;
	int text_sec;
	if (fn->lnk.sec) {
		text_sec = elf_find_or_add_custom_sec(fn->lnk.sec, fn->lnk.secf,
			ELF64_SHT_PROGBITS, ELF64_SHF_ALLOC | ELF64_SHF_EXECINSTR, al);
	} else if (is_named) {
		const char *pfx = pion_is_startup_sym(fn->name) ? ".text.startup." : ".text.";
		size_t plen = strlen(pfx), nlen = strlen(fn->name);
		char *sname = emalloc(plen + nlen + 1);
		memcpy(sname, pfx, plen);
		memcpy(sname + plen, fn->name, nlen + 1);
		text_sec = elf_add_sec(sname, ELF64_SHT_PROGBITS,
			ELF64_SHF_ALLOC | ELF64_SHF_EXECINSTR, al, 0);
		free(sname);
	} else {
		text_sec = M.elf_text_sec;
	}
	sec_align(text_sec, al);
	size_t len0 = M.secs[text_sec].buf.len;
	uint32_t sym = sym_define(fn->name, "", text_sec, (uint64_t)len0, fn->lnk.export);
	M.syms[sym].is_fn = 1;
	if (fn->lnk.weak)
		M.syms[sym].is_weak = 1;
	M.syms[sym].elf_type = ELF64_STT_FUNC;
	M.secs[text_sec].elf_has_sym = 1;

	M.cur_text_sec = text_sec;
	uint64_t *gpr_out = me_compute_gpr_out(fn);
	if (me_emit_fn(fn, gpr_out, text_sec))
		die("elf: conditional branch out of range after far retry in %s", fn->name);
	M.syms[sym].size = (uint64_t)(M.secs[text_sec].buf.len - len0);
}

/* ---- Data section emission ---- */

static int
resolve_custom_sec(const char *sec_str, const char *secf_str)
{
	char seg[32], sect[32];
	const char *p = sec_str;
	if (*p == '"')
		p++;
	size_t i = 0;
	while (*p && *p != ',' && *p != '"' && i + 1 < sizeof seg)
		seg[i++] = *p++;
	seg[i] = '\0';

	if (*p == ',') {
		p++;
	} else if (secf_str) {
		p = secf_str;
		if (*p == '"')
			p++;
	}
	i = 0;
	while (*p && *p != ',' && *p != '"' && i + 1 < sizeof sect)
		sect[i++] = *p++;
	sect[i] = '\0';

	if (sect[0] == '\0') {
		/* ELF-style single section name fallback */
		if (strcmp(seg, ".rodata") == 0)
			return SEC_CONST;
		if (strcmp(seg, ".data") == 0)
			return SEC_DATA;
		if (strcmp(seg, ".bss") == 0)
			return SEC_BSS;
		return SEC_DATA;
	}

	for (size_t k = 0; k < M.nsecs; k++) {
		if (strncmp(M.secs[k].segname, seg, 16) == 0 &&
		    strncmp(M.secs[k].sectname, sect, 16) == 0)
			return (int)k;
	}
	return add_sec(seg, sect, S_REGULAR, 0, 0);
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
			case 'n': buf_put_u8(b, '\n'); p++; break;
			case 't': buf_put_u8(b, '\t'); p++; break;
			case 'r': buf_put_u8(b, '\r'); p++; break;
			case 'b': buf_put_u8(b, '\b'); p++; break;
			case 'f': buf_put_u8(b, '\f'); p++; break;
			case 'v': buf_put_u8(b, '\v'); p++; break;
			case 'a': buf_put_u8(b, '\a'); p++; break;
			case '\\': buf_put_u8(b, '\\'); p++; break;
			case '"': buf_put_u8(b, '"'); p++; break;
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

static int
coff_shared_sec(int *slot, const char *name, uint32_t flags, uint32_t align_log2, int is_zf)
{
	if (*slot < 0)
		*slot = add_sec("", name, flags, align_log2, is_zf);
	return *slot;
}

static int
coff_resolve_custom_sec(const char *sec_str, const char *secf_str)
{
	(void)secf_str;
	const char *p = sec_str;
	size_t len = strlen(p);
	if (len >= 2 && p[0] == '"' && p[len - 1] == '"') {
		p++;
		len -= 2;
	}
	char *nm = emalloc(len + 1);
	memcpy(nm, p, len);
	nm[len] = '\0';
	for (size_t k = 0; k < M.nsecs; k++) {
		if (M.secs[k].coff_comdat_sel != 0)
			continue;
		const char *cur = M.secs[k].coff_name ? M.secs[k].coff_name : M.secs[k].sectname;
		if (strcmp(cur, nm) == 0) {
			free(nm);
			return (int)k;
		}
	}
	uint32_t flags = IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ;
	if (strncmp(nm, ".rdata", 6) != 0 && strncmp(nm, ".rodata", 7) != 0)
		flags |= IMAGE_SCN_MEM_WRITE;
	int idx = add_sec("", len <= 16 ? nm : "", flags, 0, 0);
	if (len > 16)
		M.secs[idx].coff_name = nm;
	else
		free(nm);
	return idx;
}

/* A weak data definition is one of several identical copies across objects:
 * the linker keeps any one (IMAGE_COMDAT_SELECT_ANY). */
static uint8_t
coff_dat_comdat_sel(void)
{
	return M.dat_lnk.weak ? IMAGE_COMDAT_SELECT_ANY : IMAGE_COMDAT_SELECT_NODUPLICATES;
}

static int
coff_dat_open_sec(int default_sec)
{
	if (M.dat_lnk.thread)
		die("coff: thread-local data unsupported on arm64_win");
	uint32_t al = M.dat_lnk.align > 0 ? (uint32_t)M.dat_lnk.align : 1u;
	uint32_t alg = log2_align(al);
	int is_named = (M.dat_name[0] != '"' && M.dat_name[0] != '\0');
	int is_rodata = M.dat_sec_str && !M.dat_secf_str &&
		(strcmp(M.dat_sec_str, ".rodata") == 0 || strcmp(M.dat_sec_str, "\".rodata\"") == 0);
	int sec_idx;

	if (is_rodata) {
		uint32_t fl = IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ;
		if (is_named) {
			sec_idx = add_sec("", ".rdata", fl | IMAGE_SCN_LNK_COMDAT, alg, 0);
			M.secs[sec_idx].coff_comdat_sel = coff_dat_comdat_sel();
		} else {
			sec_idx = coff_shared_sec(&M.coff_rdata_sec, ".rdata", fl, alg, 0);
		}
	} else if (M.dat_sec_str) {
		sec_idx = coff_resolve_custom_sec(M.dat_sec_str, M.dat_secf_str);
	} else if (default_sec == SEC_BSS) {
		uint32_t fl = IMAGE_SCN_CNT_UNINITIALIZED_DATA | IMAGE_SCN_MEM_READ | IMAGE_SCN_MEM_WRITE;
		if (is_named) {
			sec_idx = add_sec("", ".bss", fl | IMAGE_SCN_LNK_COMDAT, alg, 1);
			M.secs[sec_idx].coff_comdat_sel = coff_dat_comdat_sel();
		} else {
			sec_idx = coff_shared_sec(&M.coff_bss_sec, ".bss", fl, alg, 1);
		}
	} else {
		uint32_t fl = IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ | IMAGE_SCN_MEM_WRITE;
		if (is_named) {
			sec_idx = add_sec("", ".data", fl | IMAGE_SCN_LNK_COMDAT, alg, 0);
			M.secs[sec_idx].coff_comdat_sel = coff_dat_comdat_sel();
		} else {
			sec_idx = coff_shared_sec(&M.coff_data_sec, ".data", fl, alg, 0);
		}
	}

	sec_align(sec_idx, al);
	uint32_t sym = sym_define(M.dat_name, "", sec_idx, sec_size(&M.secs[sec_idx]), M.dat_lnk.export);
	if (M.dat_lnk.weak)
		M.syms[sym].is_weak = 1;
	if (M.secs[sec_idx].coff_comdat_sel == IMAGE_COMDAT_SELECT_NODUPLICATES ||
	    M.secs[sec_idx].coff_comdat_sel == IMAGE_COMDAT_SELECT_ANY)
		M.secs[sec_idx].coff_comdat_sym = (int)sym;
	return sec_idx;
}

static int
elf_dat_open_sec(int default_sec)
{
	uint32_t al = M.dat_lnk.align > 0 ? (uint32_t)M.dat_lnk.align : 1u;
	int is_named = (M.dat_name[0] != '"' && M.dat_name[0] != '\0');
	int is_rodata = M.dat_sec_str && !M.dat_secf_str && !M.dat_lnk.thread &&
		(strcmp(M.dat_sec_str, ".rodata") == 0 || strcmp(M.dat_sec_str, "\".rodata\"") == 0);
	int sec_idx;

	if (M.dat_lnk.thread) {
		sec_idx = (default_sec == SEC_BSS) ? M.elf_tbss_sec : M.elf_tdata_sec;
	} else if (is_rodata) {
		if (is_named) {
			size_t nlen = strlen(M.dat_name);
			char *sname = emalloc(8 + nlen + 1);
			memcpy(sname, ".rodata.", 8);
			memcpy(sname + 8, M.dat_name, nlen + 1);
			sec_idx = elf_add_sec(sname, ELF64_SHT_PROGBITS, ELF64_SHF_ALLOC, al, 0);
			free(sname);
			if (!M.dat_lnk.export && !M.dat_lnk.weak)
				M.secs[sec_idx].private_literal = a64_is_literal_label(M.dat_name);
		} else {
			sec_idx = M.elf_rodata_sec;
		}
	} else if (M.dat_sec_str) {
		uint32_t dt = (default_sec == SEC_BSS) ? ELF64_SHT_NOBITS : ELF64_SHT_PROGBITS;
		sec_idx = elf_find_or_add_custom_sec(M.dat_sec_str, M.dat_secf_str,
			dt, ELF64_SHF_ALLOC | ELF64_SHF_WRITE, al);
	} else if (default_sec == SEC_BSS) {
		if (is_named) {
			size_t nlen = strlen(M.dat_name);
			char *sname = emalloc(5 + nlen + 1);
			memcpy(sname, ".bss.", 5);
			memcpy(sname + 5, M.dat_name, nlen + 1);
			sec_idx = elf_add_sec(sname, ELF64_SHT_NOBITS, ELF64_SHF_ALLOC | ELF64_SHF_WRITE, al, 1);
			free(sname);
		} else {
			sec_idx = M.elf_bss_sec;
		}
	} else {
		if (is_named) {
			size_t nlen = strlen(M.dat_name);
			char *sname = emalloc(6 + nlen + 1);
			memcpy(sname, ".data.", 6);
			memcpy(sname + 6, M.dat_name, nlen + 1);
			sec_idx = elf_add_sec(sname, ELF64_SHT_PROGBITS, ELF64_SHF_ALLOC | ELF64_SHF_WRITE, al, 0);
			free(sname);
			if (!M.dat_lnk.export && !M.dat_lnk.weak)
				M.secs[sec_idx].private_literal = a64_is_literal_label(M.dat_name);
		} else {
			sec_idx = M.elf_data_sec;
		}
	}

	sec_align(sec_idx, al);
	uint64_t off = sec_size(&M.secs[sec_idx]);
	uint32_t sym = sym_define(M.dat_name, "", sec_idx, off, M.dat_lnk.export);
	if (M.dat_lnk.weak)
		M.syms[sym].is_weak = 1;
	M.syms[sym].elf_type = M.dat_lnk.thread ? ELF64_STT_TLS : ELF64_STT_OBJECT;
	M.secs[sec_idx].elf_has_sym = 1;
	M.dat_sym_idx = (int)sym;
	M.dat_sym_start = off;
	return sec_idx;
}

static int
dat_open_sec(int default_sec)
{
	if (M.obj_fmt == OBJ_COFF)
		return coff_dat_open_sec(default_sec);
	if (M.obj_fmt == OBJ_ELF)
		return elf_dat_open_sec(default_sec);

	int sec_idx = default_sec;
	const char *sfx = "";

	if (M.dat_lnk.thread) {
		sec_align(SEC_TLVVARS, 8);
		uint64_t tv_off = sec_size(&M.secs[SEC_TLVVARS]);
		sym_define(M.dat_name, "", SEC_TLVVARS, tv_off, M.dat_lnk.export);
		uint32_t boot_sym = sym_intern("__tlv_bootstrap");
		uint32_t init_sym = sym_ref_qbe(M.dat_name, "$tlv$init");
		sec_add_reloc(SEC_TLVVARS, (int32_t)tv_off, boot_sym, 0, 3, 1, ARM64_RELOC_UNSIGNED);
		buf_put_u64(&M.secs[SEC_TLVVARS].buf, 0);
		buf_put_u64(&M.secs[SEC_TLVVARS].buf, 0);
		sec_add_reloc(SEC_TLVVARS, (int32_t)(tv_off + 16), init_sym, 0, 3, 1, ARM64_RELOC_UNSIGNED);
		buf_put_u64(&M.secs[SEC_TLVVARS].buf, 0);
		sec_idx = SEC_TLVDATA;
		sfx = "$tlv$init";
	} else if (M.dat_sec_str) {
		sec_idx = resolve_custom_sec(M.dat_sec_str, M.dat_secf_str);
	}

	uint32_t al = M.dat_lnk.align > 0 ? (uint32_t)M.dat_lnk.align : 1u;
	sec_align(sec_idx, al);
	uint32_t sym = sym_define(M.dat_name, sfx, sec_idx, sec_size(&M.secs[sec_idx]),
		M.dat_lnk.thread ? 0 : M.dat_lnk.export);
	if (M.dat_lnk.weak)
		M.syms[sym].is_weak = 1;
	return sec_idx;
}

void
arm64_macho_dat(Dat *d)
{
	switch (d->type) {
	case DStart:
		free(M.dat_name);
		free(M.dat_sec_str);
		free(M.dat_secf_str);
		M.dat_name = emalloc(strlen(d->name) + 1);
		strcpy(M.dat_name, d->name);
		M.dat_lnk = *d->lnk;
		M.dat_sec_str = d->lnk->sec ? emalloc(strlen(d->lnk->sec) + 1) : 0;
		if (M.dat_sec_str) strcpy(M.dat_sec_str, d->lnk->sec);
		M.dat_secf_str = d->lnk->secf ? emalloc(strlen(d->lnk->secf) + 1) : 0;
		if (M.dat_secf_str) strcpy(M.dat_secf_str, d->lnk->secf);
		M.dat_sec_idx = -1;
		M.dat_zero = 0;
		M.dat_sym_idx = -1;
		M.dat_sym_start = 0;
		break;

	case DEnd:
		if (M.dat_lnk.common) {
			if (M.dat_zero == -1)
				die("macho: invalid common data definition");
			uint32_t idx = sym_ref_qbe(M.dat_name, "");
			SymEnt *e = &M.syms[idx];
			e->defined = 0;
			e->is_common = 1;
			e->is_export = 1;
			if (M.obj_fmt == OBJ_ELF) {
				e->elf_type = ELF64_STT_OBJECT;
				e->offset = M.dat_lnk.align > 0 ? (uint64_t)M.dat_lnk.align : 1u;
				e->size = (uint64_t)M.dat_zero;
			} else {
				e->offset = (uint64_t)M.dat_zero;
				e->common_align = log2_align(M.dat_lnk.align > 0 ? (uint32_t)M.dat_lnk.align : 1u);
			}
		} else if (M.dat_zero != -1) {
			int sec_idx = dat_open_sec(SEC_BSS);
			Sec *s = &M.secs[sec_idx];
			if (s->is_zerofill)
				s->zf_size += (uint64_t)M.dat_zero;
			else
				buf_put_zeros(&s->buf, (size_t)M.dat_zero);
			if (M.obj_fmt == OBJ_ELF && M.dat_sym_idx >= 0)
				M.syms[M.dat_sym_idx].size = (uint64_t)M.dat_zero;
		} else if (M.obj_fmt == OBJ_ELF && M.dat_sym_idx >= 0 && M.dat_sec_idx >= 0) {
			M.syms[M.dat_sym_idx].size = sec_size(&M.secs[M.dat_sec_idx]) - M.dat_sym_start;
		}
		free(M.dat_name); M.dat_name = 0;
		free(M.dat_sec_str); M.dat_sec_str = 0;
		free(M.dat_secf_str); M.dat_secf_str = 0;
		break;

	case DZ:
		if (M.dat_zero != -1) {
			M.dat_zero += d->u.num;
		} else {
			buf_put_zeros(&M.secs[M.dat_sec_idx].buf, (size_t)d->u.num);
		}
		break;

	default:
		if (M.dat_zero != -1) {
			M.dat_sec_idx = dat_open_sec(SEC_DATA);
			if (M.dat_zero > 0)
				buf_put_zeros(&M.secs[M.dat_sec_idx].buf, (size_t)M.dat_zero);
			M.dat_zero = -1;
		}
		if (d->isstr) {
			if (d->type != DB)
				err("strings only supported for 'b' currently");
			emit_ascii_str(&M.secs[M.dat_sec_idx].buf, d->u.str);
		} else if (d->isref) {
			uint32_t sym = sym_ref_qbe(d->u.ref.name, "");
			int32_t off = (int32_t)M.secs[M.dat_sec_idx].buf.len;
			if (M.obj_fmt == OBJ_ELF) {
				if (d->type == DL) {
					sec_add_reloc_ex(M.dat_sec_idx, off, sym, 0, 3, 1, R_AARCH64_ABS64, d->u.ref.off);
					buf_put_u64(&M.secs[M.dat_sec_idx].buf, 0);
				} else if (d->type == DW) {
					sec_add_reloc_ex(M.dat_sec_idx, off, sym, 0, 2, 1, R_AARCH64_ABS32, d->u.ref.off);
					buf_put_u32(&M.secs[M.dat_sec_idx].buf, 0);
				} else {
					die("elf: unsupported ref data width %d", d->type);
				}
			} else if (d->type == DL) {
				sec_add_reloc(M.dat_sec_idx, off, sym, 0, 3, 1,
					M.obj_fmt == OBJ_COFF ? IMAGE_REL_ARM64_ADDR64 : ARM64_RELOC_UNSIGNED);
				buf_put_u64(&M.secs[M.dat_sec_idx].buf, (uint64_t)d->u.ref.off);
			} else if (d->type == DW) {
				sec_add_reloc(M.dat_sec_idx, off, sym, 0, 2, 1,
					M.obj_fmt == OBJ_COFF ? IMAGE_REL_ARM64_ADDR32 : ARM64_RELOC_UNSIGNED);
				buf_put_u32(&M.secs[M.dat_sec_idx].buf, (uint32_t)d->u.ref.off);
			} else {
				die("macho: unsupported ref data width %d", d->type);
			}
		} else {
			Buf *b = &M.secs[M.dat_sec_idx].buf;
			switch (d->type) {
			case DB: buf_put_u8(b, (uint8_t)d->u.num); break;
			case DH: buf_put_u16(b, (uint16_t)d->u.num); break;
			case DW: buf_put_u32(b, (uint32_t)d->u.num); break;
			case DL: buf_put_u64(b, (uint64_t)d->u.num); break;
			default: die("macho: unexpected dat type %d", d->type);
			}
		}
		break;
	}
}

void
arm64_coff_dat(Dat *d)
{
	arm64_macho_dat(d);
}

void
arm64_elf_dat(Dat *d)
{
	arm64_macho_dat(d);
}

/* ---- Stashed floating-point literal pool ---- */

static void
emit_stash_cb(int id, bits n, int size, void *ctx)
{
	(void)ctx;
	char name[64];
	snprintf(name, sizeof name, "\"%sfp%d\"", T.asloc, id);
	if (M.obj_fmt == OBJ_ELF) {
		int sec_idx = M.elf_rodata_sec;
		sec_align(sec_idx, (uint32_t)size);
		uint32_t sym = sym_define(name, "", sec_idx, sec_size(&M.secs[sec_idx]), 0);
		M.syms[sym].elf_type = ELF64_STT_OBJECT;
		M.syms[sym].size = (uint64_t)size;
		M.secs[sec_idx].elf_has_sym = 1;
		if (size == 16) {
			buf_put_u64(&M.secs[sec_idx].buf, (uint64_t)n);
			buf_put_u64(&M.secs[sec_idx].buf, 0);
		} else if (size == 8) {
			buf_put_u64(&M.secs[sec_idx].buf, (uint64_t)n);
		} else {
			buf_put_u32(&M.secs[sec_idx].buf, (uint32_t)n);
		}
		return;
	}
	if (M.obj_fmt == OBJ_COFF) {
		int sec_idx = coff_shared_sec(&M.coff_rdata_sec, ".rdata",
			IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ, 2, 0);
		sec_align(sec_idx, (uint32_t)size);
		sym_define(name, "", sec_idx, sec_size(&M.secs[sec_idx]), 0);
		if (size == 16) {
			buf_put_u64(&M.secs[sec_idx].buf, (uint64_t)n);
			buf_put_u64(&M.secs[sec_idx].buf, 0);
		} else if (size == 8) {
			buf_put_u64(&M.secs[sec_idx].buf, (uint64_t)n);
		} else {
			buf_put_u32(&M.secs[sec_idx].buf, (uint32_t)n);
		}
		return;
	}
	if (size == 16) {
		sec_align(SEC_LIT16, 16);
		sym_define(name, "", SEC_LIT16, sec_size(&M.secs[SEC_LIT16]), 0);
		buf_put_u64(&M.secs[SEC_LIT16].buf, (uint64_t)n);
		buf_put_u64(&M.secs[SEC_LIT16].buf, 0);
	} else if (size == 8) {
		sec_align(SEC_LIT8, 8);
		sym_define(name, "", SEC_LIT8, sec_size(&M.secs[SEC_LIT8]), 0);
		buf_put_u64(&M.secs[SEC_LIT8].buf, (uint64_t)n);
	} else {
		sec_align(SEC_LIT4, 4);
		sym_define(name, "", SEC_LIT4, sec_size(&M.secs[SEC_LIT4]), 0);
		buf_put_u32(&M.secs[SEC_LIT4].buf, (uint32_t)n);
	}
}

/* ---- Public lifecycle ---- */

static void
macho_free_state(void)
{
	for (size_t i = 0; i < M.nsecs; i++) {
		free(M.secs[i].buf.data);
		free(M.secs[i].relocs);
		free(M.secs[i].coff_name);
		free(M.secs[i].elf_maps);
	}
	free(M.secs);
	for (size_t i = 0; i < M.nsyms; i++)
		free(M.syms[i].name);
	free(M.syms);
	free(M.sym_ht);
	free(M.dat_name);
	free(M.dat_sec_str);
	free(M.dat_secf_str);
	memset(&M, 0, sizeof M);
}

void
arm64_macho_begin(uint32_t platform, uint32_t minos_ver)
{
	memset(&M, 0, sizeof M);
	M.macho_platform = platform ? platform : MACHO_PLATFORM_MACOS;
	M.minos_ver = minos_ver ? minos_ver
		: ((M.macho_platform == MACHO_PLATFORM_MACOS ? 15u : 16u) << 16);
	M.obj_fmt = OBJ_MACHO;
	M.cur_text_sec = SEC_TEXT;
	M.coff_rdata_sec = -1;
	M.coff_data_sec = -1;
	M.coff_bss_sec = -1;
	M.dat_sym_idx = -1;

	add_sec("__TEXT", "__text", S_REGULAR | S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS, 2, 0);
	add_sec("__TEXT", "__const", S_REGULAR, 0, 0);
	add_sec("__TEXT", "__literal4", S_4BYTE_LITERALS, 2, 0);
	add_sec("__TEXT", "__literal8", S_8BYTE_LITERALS, 3, 0);
	add_sec("__TEXT", "__literal16", S_16BYTE_LITERALS, 4, 0);
	add_sec("__DATA", "__data", S_REGULAR, 0, 0);
	add_sec("__DATA", "__bss", S_ZEROFILL, 0, 1);
	add_sec("__DATA", "__thread_vars", S_THREAD_LOCAL_VARIABLES, 3, 0);
	add_sec("__DATA", "__thread_data", S_THREAD_LOCAL_REGULAR, 0, 0);
}

void
arm64_coff_begin(void)
{
	memset(&M, 0, sizeof M);
	M.obj_fmt = OBJ_COFF;
	M.cur_text_sec = -1;
	M.coff_rdata_sec = -1;
	M.coff_data_sec = -1;
	M.coff_bss_sec = -1;
	M.dat_sym_idx = -1;
}

void
arm64_elf_begin(void)
{
	memset(&M, 0, sizeof M);
	M.obj_fmt = OBJ_ELF;
	M.cur_text_sec = -1;
	M.coff_rdata_sec = -1;
	M.coff_data_sec = -1;
	M.coff_bss_sec = -1;
	M.dat_sym_idx = -1;

	M.elf_text_sec   = elf_add_sec(".text",   ELF64_SHT_PROGBITS, ELF64_SHF_ALLOC | ELF64_SHF_EXECINSTR, 4, 0);
	M.elf_rodata_sec = elf_add_sec(".rodata", ELF64_SHT_PROGBITS, ELF64_SHF_ALLOC, 1, 0);
	M.elf_data_sec   = elf_add_sec(".data",   ELF64_SHT_PROGBITS, ELF64_SHF_ALLOC | ELF64_SHF_WRITE, 1, 0);
	M.elf_bss_sec    = elf_add_sec(".bss",    ELF64_SHT_NOBITS,   ELF64_SHF_ALLOC | ELF64_SHF_WRITE, 1, 1);
	M.elf_tdata_sec  = elf_add_sec(".tdata",  ELF64_SHT_PROGBITS, ELF64_SHF_ALLOC | ELF64_SHF_WRITE | ELF64_SHF_TLS, 1, 0);
	M.elf_tbss_sec   = elf_add_sec(".tbss",   ELF64_SHT_NOBITS,   ELF64_SHF_ALLOC | ELF64_SHF_WRITE | ELF64_SHF_TLS, 1, 1);
	M.cur_text_sec   = M.elf_text_sec;
}

void
arm64_macho_finish(FILE *outf)
{
	iterstash(emit_stash_cb, 0);

	/* Ensure at least __text exists so MH_OBJECT is always valid even for empty files.
	 * Order non-zerofill sections before zerofill sections so every file-backed
	 * section satisfies (fileoff - seg_fileoff == vmaddr) and seg_filesize <= seg_vmsize. */
	size_t *sec_order = emalloc((M.nsecs ? M.nsecs : 1) * sizeof *sec_order);
	uint32_t n_active = 0;
	for (size_t i = 0; i < M.nsecs; i++)
		M.secs[i].out_sect_num = 0;
	for (size_t i = 0; i < M.nsecs; i++) {
		if (!M.secs[i].is_zerofill && (sec_size(&M.secs[i]) > 0 || i == SEC_TEXT)) {
			sec_order[n_active] = i;
			M.secs[i].out_sect_num = (int)(++n_active);
		}
	}
	for (size_t i = 0; i < M.nsecs; i++) {
		if (M.secs[i].is_zerofill && sec_size(&M.secs[i]) > 0) {
			sec_order[n_active] = i;
			M.secs[i].out_sect_num = (int)(++n_active);
		}
	}

	/* Load commands sizes */
	uint32_t seg_cmd_size = (uint32_t)(sizeof(SegmentCmd64) + n_active * sizeof(Section64));
	uint32_t bv_cmd_size = (uint32_t)sizeof(BuildVerCmd);
	uint32_t sym_cmd_size = (uint32_t)sizeof(SymtabCmd);
	uint32_t dysym_cmd_size = (uint32_t)sizeof(DysymtabCmd);
	uint32_t sizeofcmds = seg_cmd_size + bv_cmd_size + sym_cmd_size + dysym_cmd_size;

	/* Align seg_fileoff to the max alignment of all active file-backed sections
	 * so (seg_fileoff + s->vmaddr) is always naturally aligned to (1 << s->align_log2). */
	uint64_t max_al = 8;
	for (uint32_t oi = 0; oi < n_active; oi++) {
		Sec *s = &M.secs[sec_order[oi]];
		if (s->is_zerofill)
			continue;
		uint64_t al = 1ULL << s->align_log2;
		if (al > max_al)
			max_al = al;
	}

	/* Layout sections in vmaddr and fileoff */
	uint64_t file_pos = align_up((uint64_t)sizeof(MachHeader64) + sizeofcmds, max_al);
	uint64_t seg_fileoff = file_pos;
	uint64_t vm_pos = 0;

	for (uint32_t oi = 0; oi < n_active; oi++) {
		Sec *s = &M.secs[sec_order[oi]];
		uint64_t al = 1ULL << s->align_log2;
		vm_pos = align_up(vm_pos, al);
		s->vmaddr = vm_pos;
		uint64_t sz = sec_size(s);
		if (!s->is_zerofill) {
			if (seg_fileoff + vm_pos > 0xffffffffULL || sz > 0xffffffffULL - (seg_fileoff + vm_pos))
				die("macho: object exceeds 4 GiB offset limit");
			s->fileoff = (uint32_t)(seg_fileoff + vm_pos);
			vm_pos += sz;
			file_pos = seg_fileoff + vm_pos;
		} else {
			s->fileoff = 0;
			vm_pos += sz;
		}
	}
	uint64_t seg_filesize = file_pos - seg_fileoff;
	uint64_t seg_vmsize = vm_pos;

	/* Layout relocations */
	for (uint32_t oi = 0; oi < n_active; oi++) {
		Sec *s = &M.secs[sec_order[oi]];
		if (s->nrelocs == 0) {
			s->reloff = 0;
			continue;
		}
		file_pos = align_up(file_pos, 4);
		s->reloff = (uint32_t)file_pos;
		file_pos += s->nrelocs * sizeof(RelocInfo);
	}

	/* Sort symbols into locals, extdefs, undefs (preserving deterministic order) */
	uint32_t *order = emalloc((M.nsyms ? M.nsyms : 1) * sizeof *order);
	uint32_t *old_to_new = emalloc((M.nsyms ? M.nsyms : 1) * sizeof *old_to_new);
	uint32_t nlocal = 0, nextdef = 0, nundef = 0;
	uint32_t pos = 0;

	for (size_t i = 0; i < M.nsyms; i++) {
		if (M.syms[i].defined && !a64_sym_is_global(&M.syms[i])) {
			old_to_new[i] = pos;
			order[pos++] = (uint32_t)i;
			nlocal++;
		}
	}
	for (size_t i = 0; i < M.nsyms; i++) {
		if (M.syms[i].defined && a64_sym_is_global(&M.syms[i])) {
			old_to_new[i] = pos;
			order[pos++] = (uint32_t)i;
			nextdef++;
		}
	}
	for (size_t i = 0; i < M.nsyms; i++) {
		if (!M.syms[i].defined) {
			old_to_new[i] = pos;
			order[pos++] = (uint32_t)i;
			nundef++;
		}
	}

	/* Build string table and nlist_64 table */
	Buf strtab = { 0 };
	buf_put_u8(&strtab, 0); /* index 0 = "" */

	Nlist64 *nlists = emalloc((M.nsyms ? M.nsyms : 1) * sizeof *nlists);
	uint32_t lit_seq = 0;
	for (uint32_t ni = 0; ni < pos; ni++) {
		SymEnt *e = &M.syms[order[ni]];
		Nlist64 *nl = &nlists[ni];
		memset(nl, 0, sizeof *nl);
		nl->n_strx = (uint32_t)strtab.len;
		/* Linker-private `l` prefix lets ld64 keep atom boundaries for
		 * -dead_strip while omitting unnamed compiler literals from the
		 * linked executable's LC_SYMTAB. */
		if (e->defined && !a64_sym_is_global(e) && !e->is_fn && e->name[0] == '_' &&
		    a64_is_literal_label(e->name + 1)) {
			char lbuf[24];
			int ln = snprintf(lbuf, sizeof lbuf, "l.p.%u", lit_seq++);
			buf_put(&strtab, lbuf, (size_t)ln + 1);
		} else {
			buf_put(&strtab, e->name, strlen(e->name) + 1);
		}
		if (e->defined) {
			Sec *s = &M.secs[e->sec_idx];
			nl->n_type = (uint8_t)(N_SECT | (a64_sym_is_global(e) ? N_EXT : 0) |
				((e->is_weak || (e->is_export && a64_is_unit_chunk_sym(e->name))) ? N_PEXT : 0));
			nl->n_sect = (uint8_t)s->out_sect_num;
			nl->n_desc = e->is_weak ? N_WEAK_DEF : 0;
			nl->n_value = s->vmaddr + e->offset;
		} else if (e->is_common) {
			nl->n_type = N_UNDF | N_EXT;
			nl->n_sect = 0;
			nl->n_desc = (uint16_t)(e->common_align << 8);
			nl->n_value = e->offset;
		} else {
			nl->n_type = N_UNDF | N_EXT;
			nl->n_sect = 0;
			nl->n_desc = 0;
			nl->n_value = 0;
		}
	}
	while (strtab.len & 3u)
		buf_put_u8(&strtab, 0);

	file_pos = align_up(file_pos, 8);
	uint32_t symoff = (uint32_t)file_pos;
	file_pos += pos * sizeof(Nlist64);
	uint32_t stroff = (uint32_t)file_pos;

	/* Assemble output image in memory and write once */
	Buf out = { 0 };
	buf_reserve(&out, (size_t)(stroff + strtab.len));

	MachHeader64 hdr;
	memset(&hdr, 0, sizeof hdr);
	hdr.magic = MH_MAGIC_64;
	hdr.cputype = CPU_TYPE_ARM64;
	hdr.cpusubtype = CPU_SUBTYPE_ARM64_ALL;
	hdr.filetype = MH_OBJECT;
	hdr.ncmds = 4;
	hdr.sizeofcmds = sizeofcmds;
	hdr.flags = MH_SUBSECTIONS_VIA_SYMBOLS;
	buf_put(&out, &hdr, sizeof hdr);

	SegmentCmd64 seg;
	memset(&seg, 0, sizeof seg);
	seg.cmd = LC_SEGMENT_64;
	seg.cmdsize = seg_cmd_size;
	seg.vmaddr = 0;
	seg.vmsize = seg_vmsize;
	seg.fileoff = seg_fileoff;
	seg.filesize = seg_filesize;
	seg.maxprot = 7;
	seg.initprot = 7;
	seg.nsects = n_active;
	buf_put(&out, &seg, sizeof seg);

	for (uint32_t oi = 0; oi < n_active; oi++) {
		Sec *s = &M.secs[sec_order[oi]];
		Section64 sh;
		memset(&sh, 0, sizeof sh);
		memcpy(sh.sectname, s->sectname, 16);
		memcpy(sh.segname, s->segname, 16);
		sh.addr = s->vmaddr;
		sh.size = sec_size(s);
		sh.offset = s->fileoff;
		sh.align = s->align_log2;
		sh.reloff = s->reloff;
		sh.nreloc = (uint32_t)s->nrelocs;
		sh.flags = s->flags;
		buf_put(&out, &sh, sizeof sh);
	}

	BuildVerCmd bv;
	memset(&bv, 0, sizeof bv);
	bv.cmd = LC_BUILD_VERSION;
	bv.cmdsize = bv_cmd_size;
	bv.platform = M.macho_platform;
	bv.minos = M.minos_ver;
	bv.sdk = (M.macho_platform == MACHO_PLATFORM_MACOS) ? M.minos_ver : 0u;
	bv.ntools = 0;
	buf_put(&out, &bv, sizeof bv);

	SymtabCmd st;
	memset(&st, 0, sizeof st);
	st.cmd = LC_SYMTAB;
	st.cmdsize = sym_cmd_size;
	st.symoff = symoff;
	st.nsyms = pos;
	st.stroff = stroff;
	st.strsize = (uint32_t)strtab.len;
	buf_put(&out, &st, sizeof st);

	DysymtabCmd dst;
	memset(&dst, 0, sizeof dst);
	dst.cmd = LC_DYSYMTAB;
	dst.cmdsize = dysym_cmd_size;
	dst.ilocalsym = 0;
	dst.nlocalsym = nlocal;
	dst.iextdefsym = nlocal;
	dst.nextdefsym = nextdef;
	dst.iundefsym = nlocal + nextdef;
	dst.nundefsym = nundef;
	buf_put(&out, &dst, sizeof dst);

	/* Write section data */
	for (uint32_t oi = 0; oi < n_active; oi++) {
		Sec *s = &M.secs[sec_order[oi]];
		if (s->is_zerofill)
			continue;
		if (out.len < s->fileoff)
			buf_put_zeros(&out, s->fileoff - out.len);
		buf_put(&out, s->buf.data, s->buf.len);
	}

	/* Write relocation tables */
	for (uint32_t oi = 0; oi < n_active; oi++) {
		Sec *s = &M.secs[sec_order[oi]];
		if (s->nrelocs == 0)
			continue;
		if (out.len < s->reloff)
			buf_put_zeros(&out, s->reloff - out.len);
		for (size_t r = 0; r < s->nrelocs; r++) {
			Reloc *rel = &s->relocs[r];
			uint32_t snum = rel->is_extern ? old_to_new[rel->sym_idx] : rel->sym_idx;
			RelocInfo ri;
			ri.r_address = rel->offset;
			ri.r_info = pack_reloc_info(snum, rel->pcrel, rel->length, rel->is_extern, rel->type);
			buf_put(&out, &ri, sizeof ri);
		}
	}

	/* Write symbol table and string table */
	if (out.len < symoff)
		buf_put_zeros(&out, symoff - out.len);
	buf_put(&out, nlists, pos * sizeof(Nlist64));
	buf_put(&out, strtab.data, strtab.len);

	if (fwrite(out.data, 1, out.len, outf) != out.len)
		die("macho: failed to write object file");

	/* Cleanup */
	free(out.data);
	free(nlists);
	free(strtab.data);
	free(order);
	free(old_to_new);
	free(sec_order);
	macho_free_state();
}

/* ---- PE/COFF (standard & BIGOBJ) object writer for arm64_win ---- */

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
arm64_coff_finish(FILE *outf)
{
	iterstash(emit_stash_cb, 0);

	/* Ensure at least one section exists even for empty translation units */
	if (M.nsecs == 0)
		add_sec("", ".text", IMAGE_SCN_CNT_CODE | IMAGE_SCN_MEM_EXECUTE | IMAGE_SCN_MEM_READ, 2, 0);

	uint32_t n_active = (uint32_t)M.nsecs;
	for (size_t i = 0; i < M.nsecs; i++)
		M.secs[i].out_sect_num = (int)(i + 1);

	int is_bigobj = (n_active > COFF_MAX_STD_SECTIONS);

	/* String table begins with 4-byte total byte length (patched below) */
	Buf strtab = { 0 };
	buf_put_u32(&strtab, 4);

	/* Encode section header names up front so strtab order is deterministic */
	uint8_t (*sec_names)[8] = emalloc(M.nsecs * sizeof *sec_names);
	for (size_t i = 0; i < M.nsecs; i++) {
		const char *nm = M.secs[i].coff_name ? M.secs[i].coff_name : M.secs[i].sectname;
		coff_encode_name8(nm, sec_names[i], &strtab, 1);
	}

	/* Build COFF symbol table (18 B/entry standard, 20 B/entry BIGOBJ) */
	uint32_t *sym_to_coff = emalloc((M.nsyms ? M.nsyms : 1) * sizeof *sym_to_coff);
	for (size_t i = 0; i < M.nsyms; i++)
		sym_to_coff[i] = UINT32_MAX;

	Buf sym_buf = { 0 };
	uint32_t n_coff_syms = 0;
	uint32_t lit_seq = 0;

	/* Step A: emit section symbol + aux for every section, and immediately
	 * follow primary COMDAT sections with their COMDAT symbol (PE/COFF rule). */
	for (size_t i = 0; i < M.nsecs; i++) {
		Sec *s = &M.secs[i];
		const char *snm = s->coff_name ? s->coff_name : s->sectname;
		uint8_t sname8[8];
		coff_encode_name8(snm, sname8, &strtab, 0);

		s->coff_sec_sym_out = n_coff_syms;
		coff_emit_sym(&sym_buf, is_bigobj, sname8, 0, s->out_sect_num, 0, IMAGE_SYM_CLASS_STATIC, 1);
		n_coff_syms++;

		int is_primary_comdat = (s->coff_comdat_sel == IMAGE_COMDAT_SELECT_NODUPLICATES ||
			s->coff_comdat_sel == IMAGE_COMDAT_SELECT_ANY);
		uint32_t aux_num = 0;
		if (s->coff_comdat_sel == IMAGE_COMDAT_SELECT_ASSOCIATIVE)
			aux_num = (uint32_t)M.secs[s->coff_assoc_sec].out_sect_num;
		else if (is_primary_comdat)
			aux_num = (uint32_t)s->out_sect_num;
		uint16_t aux_nrel = s->nrelocs >= 0xffffu ? 0xffffu : (uint16_t)s->nrelocs;
		coff_emit_aux_sec(&sym_buf, is_bigobj, (uint32_t)sec_size(s), aux_nrel, 0,
			aux_num, s->coff_comdat_sel);
		n_coff_syms++;

		if (is_primary_comdat && s->coff_comdat_sym >= 0) {
			uint32_t si = (uint32_t)s->coff_comdat_sym;
			SymEnt *e = &M.syms[si];
			uint8_t name8[8];
			const char *cname = e->name;
			char lbuf[16];
			if (!a64_sym_is_global(e) && !e->is_fn && a64_is_literal_label(e->name)) {
				snprintf(lbuf, sizeof lbuf, ".L%u", lit_seq++);
				cname = lbuf;
			}
			coff_encode_name8(cname, name8, &strtab, 0);
			sym_to_coff[si] = n_coff_syms;
			coff_emit_sym(&sym_buf, is_bigobj, name8, (uint32_t)e->offset, s->out_sect_num,
				e->is_fn ? IMAGE_SYM_DTYPE_FUNCTION : 0u,
				a64_sym_is_global(e) ? IMAGE_SYM_CLASS_EXTERNAL : IMAGE_SYM_CLASS_STATIC, 0);
			n_coff_syms++;
		}
	}

	/* Step B: emit all remaining defined, common, and undefined external symbols */
	for (size_t i = 0; i < M.nsyms; i++) {
		if (sym_to_coff[i] != UINT32_MAX)
			continue;
		SymEnt *e = &M.syms[i];
		uint8_t name8[8];
		const char *cname = e->name;
		char lbuf[16];
		if (e->defined && !a64_sym_is_global(e) && !e->is_fn && a64_is_literal_label(e->name)) {
			snprintf(lbuf, sizeof lbuf, ".L%u", lit_seq++);
			cname = lbuf;
		}
		coff_encode_name8(cname, name8, &strtab, 0);
		sym_to_coff[i] = n_coff_syms;
		if (e->defined) {
			Sec *s = &M.secs[e->sec_idx];
			coff_emit_sym(&sym_buf, is_bigobj, name8, (uint32_t)e->offset, s->out_sect_num,
				e->is_fn ? IMAGE_SYM_DTYPE_FUNCTION : 0u,
				a64_sym_is_global(e) ? IMAGE_SYM_CLASS_EXTERNAL : IMAGE_SYM_CLASS_STATIC, 0);
		} else if (e->is_common) {
			coff_emit_sym(&sym_buf, is_bigobj, name8, (uint32_t)e->offset, 0,
				0, IMAGE_SYM_CLASS_EXTERNAL, 0);
		} else {
			coff_emit_sym(&sym_buf, is_bigobj, name8, 0, 0,
				0, IMAGE_SYM_CLASS_EXTERNAL, 0);
		}
		n_coff_syms++;
	}

	/* Patch 4-byte string table length */
	uint32_t strtab_len = (uint32_t)strtab.len;
	strtab.data[0] = (uint8_t)(strtab_len & 0xffu);
	strtab.data[1] = (uint8_t)((strtab_len >> 8) & 0xffu);
	strtab.data[2] = (uint8_t)((strtab_len >> 16) & 0xffu);
	strtab.data[3] = (uint8_t)((strtab_len >> 24) & 0xffu);

	/* Compute file layout */
	uint64_t hdr_size = is_bigobj ? 56ULL : 20ULL;
	uint64_t file_pos = hdr_size + (uint64_t)n_active * 40ULL;

	for (size_t i = 0; i < M.nsecs; i++) {
		Sec *s = &M.secs[i];
		if (!s->is_zerofill && s->buf.len > 0) {
			file_pos = align_up(file_pos, 4);
			s->fileoff = (uint32_t)file_pos;
			file_pos += s->buf.len;
		} else {
			s->fileoff = 0;
		}
		if (s->nrelocs > 0) {
			file_pos = align_up(file_pos, 4);
			s->reloff = (uint32_t)file_pos;
			size_t n_emit = s->nrelocs + (s->nrelocs >= 0xffffu ? 1u : 0u);
			file_pos += (uint64_t)n_emit * 10ULL;
		} else {
			s->reloff = 0;
		}
	}
	file_pos = align_up(file_pos, 4);
	uint32_t ptr_sym = (uint32_t)file_pos;
	if (file_pos + sym_buf.len + strtab.len > 0xffffffffULL)
		die("coff: object file exceeds 4GB COFF offset limit");

	Buf out = { 0 };
	buf_reserve(&out, (size_t)(file_pos + sym_buf.len + strtab.len));

	/* Write COFF or BIGOBJ file header */
	if (is_bigobj) {
		static const uint8_t bigobj_clsid[16] = {
			0xc7, 0xa1, 0xba, 0xd1, 0xee, 0xba, 0xa9, 0x4b,
			0xaf, 0x20, 0xfa, 0xf6, 0x6a, 0xa4, 0xdc, 0xb8
		};
		buf_put_u16(&out, 0u);                         /* Sig1 */
		buf_put_u16(&out, 0xffffu);                    /* Sig2 */
		buf_put_u16(&out, 2u);                         /* Version */
		buf_put_u16(&out, IMAGE_FILE_MACHINE_ARM64);   /* Machine */
		buf_put_u32(&out, 0u);                         /* TimeDateStamp */
		buf_put(&out, bigobj_clsid, 16);               /* ClassID */
		buf_put_u32(&out, 0u);                         /* SizeOfData */
		buf_put_u32(&out, 0u);                         /* Flags */
		buf_put_u32(&out, 0u);                         /* MetaDataSize */
		buf_put_u32(&out, 0u);                         /* MetaDataOffset */
		buf_put_u32(&out, n_active);                   /* NumberOfSections */
		buf_put_u32(&out, ptr_sym);                    /* PointerToSymbolTable */
		buf_put_u32(&out, n_coff_syms);                /* NumberOfSymbols */
	} else {
		buf_put_u16(&out, IMAGE_FILE_MACHINE_ARM64);   /* Machine */
		buf_put_u16(&out, (uint16_t)n_active);         /* NumberOfSections */
		buf_put_u32(&out, 0u);                         /* TimeDateStamp */
		buf_put_u32(&out, ptr_sym);                    /* PointerToSymbolTable */
		buf_put_u32(&out, n_coff_syms);                /* NumberOfSymbols */
		buf_put_u16(&out, 0u);                         /* SizeOfOptionalHeader */
		buf_put_u16(&out, 0u);                         /* Characteristics */
	}

	/* Write 40-byte IMAGE_SECTION_HEADER entries */
	for (size_t i = 0; i < M.nsecs; i++) {
		Sec *s = &M.secs[i];
		uint32_t alg = s->align_log2 > 13u ? 13u : s->align_log2;
		uint32_t ch = s->flags | ((alg + 1u) << 20);
		uint16_t nrel_hdr = (uint16_t)s->nrelocs;
		if (s->nrelocs >= 0xffffu) {
			ch |= IMAGE_SCN_LNK_NRELOC_OVFL;
			nrel_hdr = 0xffffu;
		}
		buf_put(&out, sec_names[i], 8);
		buf_put_u32(&out, 0u);                  /* VirtualSize */
		buf_put_u32(&out, 0u);                  /* VirtualAddress */
		buf_put_u32(&out, (uint32_t)sec_size(s)); /* SizeOfRawData */
		buf_put_u32(&out, s->fileoff);          /* PointerToRawData */
		buf_put_u32(&out, s->reloff);           /* PointerToRelocations */
		buf_put_u32(&out, 0u);                  /* PointerToLinenumbers */
		buf_put_u16(&out, nrel_hdr);            /* NumberOfRelocations */
		buf_put_u16(&out, 0u);                  /* NumberOfLinenumbers */
		buf_put_u32(&out, ch);                  /* Characteristics */
	}

	/* Write section data and 10-byte IMAGE_RELOCATION tables */
	for (size_t i = 0; i < M.nsecs; i++) {
		Sec *s = &M.secs[i];
		if (!s->is_zerofill && s->buf.len > 0) {
			if (out.len < s->fileoff)
				buf_put_zeros(&out, s->fileoff - out.len);
			buf_put(&out, s->buf.data, s->buf.len);
		}
		if (s->nrelocs > 0) {
			if (out.len < s->reloff)
				buf_put_zeros(&out, s->reloff - out.len);
			if (s->nrelocs >= 0xffffu) {
				buf_put_u32(&out, (uint32_t)(s->nrelocs + 1u));
				buf_put_u32(&out, 0u);
				buf_put_u16(&out, 0u);
			}
			for (size_t r = 0; r < s->nrelocs; r++) {
				Reloc *rel = &s->relocs[r];
				uint32_t snum = rel->is_extern
					? sym_to_coff[rel->sym_idx]
					: M.secs[rel->sym_idx].coff_sec_sym_out;
				buf_put_u32(&out, (uint32_t)rel->offset);
				buf_put_u32(&out, snum);
				buf_put_u16(&out, (uint16_t)rel->type);
			}
		}
	}

	/* Write COFF symbol table and string table */
	if (out.len < ptr_sym)
		buf_put_zeros(&out, ptr_sym - out.len);
	buf_put(&out, sym_buf.data, sym_buf.len);
	buf_put(&out, strtab.data, strtab.len);

	if (fwrite(out.data, 1, out.len, outf) != out.len)
		die("coff: failed to write object file");

	free(out.data);
	free(sym_buf.data);
	free(strtab.data);
	free(sym_to_coff);
	free(sec_names);
	macho_free_state();
}

static uint32_t
elf_strtab_add(Buf *st, const char *s)
{
	uint32_t off = (uint32_t)st->len;
	buf_put(st, s, strlen(s) + 1);
	return off;
}

static int
a64_is_pion_internal_sym(const char *n)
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
arm64_elf_finish(FILE *outf)
{
	iterstash(emit_stash_cb, 0);

	Buf shstrtab = { 0 };
	buf_put_u8(&shstrtab, 0);

	uint32_t shndx = 1;
	for (size_t i = 0; i < M.nsecs; i++) {
		Sec *s = &M.secs[i];
		if (sec_size(s) > 0 || s->elf_has_sym || (int)i == M.elf_text_sec) {
			s->out_sect_num = (int)(shndx++);
			if (s->nrelocs > 0) {
				s->elf_rela_sh_name_off = (uint32_t)shstrtab.len;
				buf_put(&shstrtab, ".rela", 5);
			}
			s->elf_sh_name_off = elf_strtab_add(&shstrtab, s->coff_name);
		} else {
			s->out_sect_num = 0;
		}
	}

	uint32_t gnu_stack_shndx = shndx++;
	uint32_t gnu_stack_name = elf_strtab_add(&shstrtab, ".note.GNU-stack");

	for (size_t i = 0; i < M.nsecs; i++) {
		Sec *s = &M.secs[i];
		if (s->out_sect_num && s->nrelocs > 0)
			shndx++;
	}

	uint32_t symtab_shndx = shndx++;
	uint32_t symtab_name = elf_strtab_add(&shstrtab, ".symtab");
	uint32_t strtab_shndx = shndx++;
	uint32_t strtab_name = elf_strtab_add(&shstrtab, ".strtab");
	uint32_t shstrtab_shndx = shndx++;
	uint32_t shstrtab_name = elf_strtab_add(&shstrtab, ".shstrtab");
	uint32_t addrsig_shndx = shndx++;
	uint32_t addrsig_name = elf_strtab_add(&shstrtab, ".llvm_addrsig");

	int need_xindex = (shndx >= ELF64_SHN_LORESERVE);
	uint32_t symtab_shndx_sec = 0;
	uint32_t symtab_shndx_name = 0;
	if (need_xindex) {
		symtab_shndx_sec = shndx++;
		symtab_shndx_name = elf_strtab_add(&shstrtab, ".symtab_shndx");
	}
	uint32_t total_shnum = shndx;

	/* Count AArch64 ELF mapping symbols ($x at offset 0 of every non-empty
	 * executable section, plus $d/$x around inline jump tables) so lld's
	 * --fix-cortex-a53-843419 (default on Android NDK) and objdump/perf
	 * classify code vs jump-table data accurately. */
	uint32_t n_map_syms = 0;
	for (size_t i = 0; i < M.nsecs; i++) {
		Sec *s = &M.secs[i];
		if (!s->out_sect_num || !(s->elf_sh_flags & ELF64_SHF_EXECINSTR))
			continue;
		uint64_t ssz = sec_size(s);
		if (ssz == 0)
			continue;
		n_map_syms++; /* $x at offset 0 */
		for (size_t k = 0; k < s->n_elf_maps; k++) {
			if (s->elf_maps[k].offset < ssz)
				n_map_syms++;
		}
	}

	/* Sort symbols: STB_LOCAL first (regular locals + mapping symbols),
	 * then STB_GLOBAL (defined, common, undef). */
	uint32_t *order = emalloc((M.nsyms ? M.nsyms : 1) * sizeof *order);
	uint32_t *old_to_new = emalloc((M.nsyms ? M.nsyms : 1) * sizeof *old_to_new);
	uint32_t nlocal = 0;
	uint32_t pos = 0;

	/* A local STT_FILE symbol with a fixed name heads the locals whenever there
	 * are any: without one, GNU ld names the input object's locals after its
	 * file name, and Pion objects are named by CAS key, so two byte-identical
	 * objects with different keys would link into different executables. */
	uint32_t fsym = n_map_syms > 0 ? 1u : 0u;
	for (size_t i = 0; i < M.nsyms; i++)
		if (M.syms[i].defined && !a64_sym_is_global(&M.syms[i]))
			fsym = 1;
	uint32_t base = 1u + fsym;

	for (size_t i = 0; i < M.nsyms; i++) {
		if (M.syms[i].defined && !a64_sym_is_global(&M.syms[i])) {
			old_to_new[i] = base + pos;
			order[pos++] = (uint32_t)i;
			nlocal++;
		}
	}
	for (size_t i = 0; i < M.nsyms; i++) {
		if (M.syms[i].defined && a64_sym_is_global(&M.syms[i])) {
			old_to_new[i] = base + pos + n_map_syms;
			order[pos++] = (uint32_t)i;
		}
	}
	for (size_t i = 0; i < M.nsyms; i++) {
		if (!M.syms[i].defined) {
			old_to_new[i] = base + pos + n_map_syms;
			order[pos++] = (uint32_t)i;
		}
	}

	uint32_t total_syms = base + pos + n_map_syms;
	uint32_t first_global = base + nlocal + n_map_syms;

	Buf strtab = { 0 };
	buf_put_u8(&strtab, 0);

	A64Elf64_Sym *esyms = calloc(total_syms, sizeof *esyms);
	uint32_t *xshndx = need_xindex ? calloc(total_syms, sizeof *xshndx) : 0;
	if (!esyms || (need_xindex && !xshndx))
		die("elf: out of memory");
	if (fsym) {
		esyms[1].st_name = elf_strtab_add(&strtab, "pion");
		esyms[1].st_info = ELF64_ST_INFO(ELF64_STB_LOCAL, ELF64_STT_FILE);
		esyms[1].st_shndx = ELF64_SHN_ABS;
	}

	for (uint32_t ni = 0; ni < pos; ni++) {
		SymEnt *e = &M.syms[order[ni]];
		uint32_t out_idx = (ni < nlocal) ? (base + ni) : (base + ni + n_map_syms);
		A64Elf64_Sym *es = &esyms[out_idx];
		/* Mirror amd64/elf.c: a private literal owning its whole input section
		 * can be referenced via a local STT_SECTION symbol with st_name == 0. */
		if (e->defined && !a64_sym_is_global(e) && !e->keep_name && e->elf_type == ELF64_STT_OBJECT &&
		    M.secs[e->sec_idx].private_literal && e->offset == 0 &&
		    e->size == M.secs[e->sec_idx].buf.len) {
			uint32_t sidx = (uint32_t)M.secs[e->sec_idx].out_sect_num;
			es->st_info = ELF64_ST_INFO(ELF64_STB_LOCAL, ELF64_STT_SECTION);
			if (sidx >= ELF64_SHN_LORESERVE) {
				es->st_shndx = ELF64_SHN_XINDEX;
				xshndx[out_idx] = sidx;
			} else {
				es->st_shndx = (uint16_t)sidx;
			}
			continue;
		}
		es->st_name = elf_strtab_add(&strtab, e->name);
		if (e->defined) {
			uint32_t sidx = (uint32_t)M.secs[e->sec_idx].out_sect_num;
			uint8_t bind = e->is_weak ? ELF64_STB_WEAK : (e->is_export ? ELF64_STB_GLOBAL : ELF64_STB_LOCAL);
			es->st_info = ELF64_ST_INFO(bind, e->elf_type);
			/* ELF64 STB_WEAK + STV_HIDDEN pairs with per-function `.text.<sym>`
			 * and default `--gc-sections` to reclaim unselected weak copies. */
			if (e->is_weak || (e->is_export && a64_is_pion_internal_sym(e->name)))
				es->st_other = ELF64_STV_HIDDEN;
			if (sidx >= ELF64_SHN_LORESERVE) {
				es->st_shndx = ELF64_SHN_XINDEX;
				xshndx[out_idx] = sidx;
			} else {
				es->st_shndx = (uint16_t)sidx;
			}
			es->st_value = e->offset;
			es->st_size = e->size;
		} else if (e->is_common) {
			es->st_info = ELF64_ST_INFO(ELF64_STB_GLOBAL, e->elf_type ? e->elf_type : ELF64_STT_OBJECT);
			es->st_shndx = ELF64_SHN_COMMON;
			es->st_value = e->offset; /* alignment in bytes */
			es->st_size = e->size;
		} else {
			es->st_info = ELF64_ST_INFO(ELF64_STB_GLOBAL, ELF64_STT_NOTYPE);
			es->st_shndx = ELF64_SHN_UNDEF;
			es->st_value = 0;
			es->st_size = 0;
		}
	}

	if (n_map_syms > 0) {
		uint32_t map_x_name = elf_strtab_add(&strtab, "$x");
		uint32_t map_d_name = 0;
		uint32_t mi = base + nlocal;
		for (size_t i = 0; i < M.nsecs; i++) {
			Sec *s = &M.secs[i];
			if (!s->out_sect_num || !(s->elf_sh_flags & ELF64_SHF_EXECINSTR))
				continue;
			uint64_t ssz = sec_size(s);
			if (ssz == 0)
				continue;
			uint32_t sidx = (uint32_t)s->out_sect_num;
			A64Elf64_Sym *es = &esyms[mi];
			es->st_name = map_x_name;
			es->st_info = ELF64_ST_INFO(ELF64_STB_LOCAL, ELF64_STT_NOTYPE);
			if (sidx >= ELF64_SHN_LORESERVE) {
				es->st_shndx = ELF64_SHN_XINDEX;
				xshndx[mi] = sidx;
			} else {
				es->st_shndx = (uint16_t)sidx;
			}
			es->st_value = 0;
			es->st_size = 0;
			mi++;
			for (size_t k = 0; k < s->n_elf_maps; k++) {
				if (s->elf_maps[k].offset >= ssz)
					continue;
				if (s->elf_maps[k].is_data && map_d_name == 0)
					map_d_name = elf_strtab_add(&strtab, "$d");
				es = &esyms[mi];
				es->st_name = s->elf_maps[k].is_data ? map_d_name : map_x_name;
				es->st_info = ELF64_ST_INFO(ELF64_STB_LOCAL, ELF64_STT_NOTYPE);
				if (sidx >= ELF64_SHN_LORESERVE) {
					es->st_shndx = ELF64_SHN_XINDEX;
					xshndx[mi] = sidx;
				} else {
					es->st_shndx = (uint16_t)sidx;
				}
				es->st_value = s->elf_maps[k].offset;
				es->st_size = 0;
				mi++;
			}
		}
		assert(mi == first_global);
	}

	/* Address-significance table (SHT_LLVM_ADDRSIG), as in amd64/elf.c: every
	 * symbol defined in a non-executable section plus every symbol a
	 * relocation other than a direct call or tail call (R_AARCH64_CALL26,
	 * R_AARCH64_JUMP26) refers to, as
	 * ULEB128 final .symtab indices; code reached only through calls
	 * (including $x/$d mapping symbols) stays foldable by lld/mold
	 * `--icf=safe`. SHF_EXCLUDE keeps it out of every linked image. */
	Buf addrsig = { 0 };
	{
		uint8_t *sec_exec = calloc(total_shnum, 1);
		uint8_t *sig = calloc(total_syms, 1);
		if (!sec_exec || !sig)
			die("elf: out of memory");
		for (size_t i = 0; i < M.nsecs; i++) {
			Sec *s = &M.secs[i];
			if (!s->out_sect_num)
				continue;
			if (s->elf_sh_flags & ELF64_SHF_EXECINSTR)
				sec_exec[s->out_sect_num] = 1;
			for (size_t r = 0; r < s->nrelocs; r++) {
				Reloc *rel = &s->relocs[r];
				if (rel->type != R_AARCH64_CALL26
				&& rel->type != R_AARCH64_JUMP26)
					sig[old_to_new[rel->sym_idx]] = 1;
			}
		}
		for (uint32_t k = 1; k < total_syms; k++) {
			uint32_t shn = esyms[k].st_shndx;
			if (shn == ELF64_SHN_XINDEX)
				shn = xshndx[k];
			else if (shn >= ELF64_SHN_LORESERVE)
				shn = ELF64_SHN_UNDEF;
			if (shn != ELF64_SHN_UNDEF && shn < total_shnum && !sec_exec[shn])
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
	uint64_t file_pos = sizeof(A64Elf64_Ehdr);
	for (size_t i = 0; i < M.nsecs; i++) {
		Sec *s = &M.secs[i];
		if (!s->out_sect_num)
			continue;
		if (s->is_zerofill) {
			s->elf_fileoff = file_pos;
		} else {
			uint64_t al = 1ULL << s->align_log2;
			file_pos = align_up(file_pos, al);
			s->elf_fileoff = file_pos;
			file_pos += s->buf.len;
		}
	}

	uint64_t gnu_stack_off = file_pos;

	for (size_t i = 0; i < M.nsecs; i++) {
		Sec *s = &M.secs[i];
		if (!s->out_sect_num || s->nrelocs == 0)
			continue;
		file_pos = align_up(file_pos, 8);
		s->elf_rela_fileoff = file_pos;
		file_pos += (uint64_t)s->nrelocs * sizeof(A64Elf64_Rela);
	}

	file_pos = align_up(file_pos, 8);
	uint64_t symtab_off = file_pos;
	file_pos += (uint64_t)total_syms * sizeof(A64Elf64_Sym);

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
	uint64_t total_file_size = shoff + (uint64_t)total_shnum * sizeof(A64Elf64_Shdr);

	Buf out = { 0 };
	buf_reserve(&out, (size_t)total_file_size);

	A64Elf64_Ehdr ehdr;
	memset(&ehdr, 0, sizeof ehdr);
	ehdr.e_ident[0] = 0x7f;
	ehdr.e_ident[1] = 'E';
	ehdr.e_ident[2] = 'L';
	ehdr.e_ident[3] = 'F';
	ehdr.e_ident[4] = ELF64_CLASS64;
	ehdr.e_ident[5] = ELF64_DATA2LSB;
	ehdr.e_ident[6] = ELF64_EV_CURRENT;
	ehdr.e_ident[7] = ELF64_OSABI_NONE;
	ehdr.e_type = ELF64_ET_REL;
	ehdr.e_machine = ELF64_EM_AARCH64;
	ehdr.e_version = ELF64_EV_CURRENT;
	ehdr.e_shoff = shoff;
	ehdr.e_ehsize = sizeof(A64Elf64_Ehdr);
	ehdr.e_shentsize = sizeof(A64Elf64_Shdr);
	ehdr.e_shnum = (total_shnum >= ELF64_SHN_LORESERVE) ? 0u : (uint16_t)total_shnum;
	ehdr.e_shstrndx = (shstrtab_shndx >= ELF64_SHN_LORESERVE) ? ELF64_SHN_XINDEX : (uint16_t)shstrtab_shndx;
	buf_put(&out, &ehdr, sizeof ehdr);

	/* Write section contents */
	for (size_t i = 0; i < M.nsecs; i++) {
		Sec *s = &M.secs[i];
		if (!s->out_sect_num || s->is_zerofill)
			continue;
		if (out.len < s->elf_fileoff)
			buf_put_zeros(&out, (size_t)(s->elf_fileoff - out.len));
		buf_put(&out, s->buf.data, s->buf.len);
	}

	/* Write .rela.* sections */
	for (size_t i = 0; i < M.nsecs; i++) {
		Sec *s = &M.secs[i];
		if (!s->out_sect_num || s->nrelocs == 0)
			continue;
		if (out.len < s->elf_rela_fileoff)
			buf_put_zeros(&out, (size_t)(s->elf_rela_fileoff - out.len));
		for (size_t r = 0; r < s->nrelocs; r++) {
			Reloc *rel = &s->relocs[r];
			A64Elf64_Rela er;
			er.r_offset = (uint64_t)(uint32_t)rel->offset;
			er.r_info = ELF64_R_INFO(old_to_new[rel->sym_idx], rel->type);
			er.r_addend = rel->addend;
			buf_put(&out, &er, sizeof er);
		}
	}

	/* Write .symtab, .strtab, .shstrtab, optional .symtab_shndx */
	if (out.len < symtab_off)
		buf_put_zeros(&out, (size_t)(symtab_off - out.len));
	buf_put(&out, esyms, (size_t)total_syms * sizeof(A64Elf64_Sym));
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
	A64Elf64_Shdr sh;
	memset(&sh, 0, sizeof sh);
	if (total_shnum >= ELF64_SHN_LORESERVE)
		sh.sh_size = total_shnum;
	if (shstrtab_shndx >= ELF64_SHN_LORESERVE)
		sh.sh_link = shstrtab_shndx;
	buf_put(&out, &sh, sizeof sh);

	/* Active content sections */
	for (size_t i = 0; i < M.nsecs; i++) {
		Sec *s = &M.secs[i];
		if (!s->out_sect_num)
			continue;
		memset(&sh, 0, sizeof sh);
		sh.sh_name = s->elf_sh_name_off;
		sh.sh_type = s->elf_sh_type;
		sh.sh_flags = s->elf_sh_flags;
		sh.sh_offset = s->elf_fileoff;
		sh.sh_size = sec_size(s);
		sh.sh_addralign = 1ULL << s->align_log2;
		buf_put(&out, &sh, sizeof sh);
	}

	/* .note.GNU-stack */
	memset(&sh, 0, sizeof sh);
	sh.sh_name = gnu_stack_name;
	sh.sh_type = ELF64_SHT_PROGBITS;
	sh.sh_offset = gnu_stack_off;
	sh.sh_addralign = 1;
	buf_put(&out, &sh, sizeof sh);
	(void)gnu_stack_shndx;

	/* .rela.* sections */
	for (size_t i = 0; i < M.nsecs; i++) {
		Sec *s = &M.secs[i];
		if (!s->out_sect_num || s->nrelocs == 0)
			continue;
		memset(&sh, 0, sizeof sh);
		sh.sh_name = s->elf_rela_sh_name_off;
		sh.sh_type = ELF64_SHT_RELA;
		sh.sh_flags = ELF64_SHF_INFO_LINK;
		sh.sh_offset = s->elf_rela_fileoff;
		sh.sh_size = (uint64_t)s->nrelocs * sizeof(A64Elf64_Rela);
		sh.sh_link = symtab_shndx;
		sh.sh_info = (uint32_t)s->out_sect_num;
		sh.sh_addralign = 8;
		sh.sh_entsize = sizeof(A64Elf64_Rela);
		buf_put(&out, &sh, sizeof sh);
	}

	/* .symtab */
	memset(&sh, 0, sizeof sh);
	sh.sh_name = symtab_name;
	sh.sh_type = ELF64_SHT_SYMTAB;
	sh.sh_offset = symtab_off;
	sh.sh_size = (uint64_t)total_syms * sizeof(A64Elf64_Sym);
	sh.sh_link = strtab_shndx;
	sh.sh_info = first_global;
	sh.sh_addralign = 8;
	sh.sh_entsize = sizeof(A64Elf64_Sym);
	buf_put(&out, &sh, sizeof sh);

	/* .strtab */
	memset(&sh, 0, sizeof sh);
	sh.sh_name = strtab_name;
	sh.sh_type = ELF64_SHT_STRTAB;
	sh.sh_offset = strtab_off;
	sh.sh_size = strtab.len;
	sh.sh_addralign = 1;
	buf_put(&out, &sh, sizeof sh);

	/* .shstrtab */
	memset(&sh, 0, sizeof sh);
	sh.sh_name = shstrtab_name;
	sh.sh_type = ELF64_SHT_STRTAB;
	sh.sh_offset = shstrtab_off;
	sh.sh_size = shstrtab.len;
	sh.sh_addralign = 1;
	buf_put(&out, &sh, sizeof sh);

	/* .llvm_addrsig */
	memset(&sh, 0, sizeof sh);
	sh.sh_name = addrsig_name;
	sh.sh_type = ELF64_SHT_LLVM_ADDRSIG;
	sh.sh_flags = ELF64_SHF_EXCLUDE;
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
		sh.sh_type = ELF64_SHT_SYMTAB_SHNDX;
		sh.sh_offset = xshndx_off;
		sh.sh_size = (uint64_t)total_syms * sizeof(uint32_t);
		sh.sh_link = symtab_shndx;
		sh.sh_addralign = 4;
		sh.sh_entsize = sizeof(uint32_t);
		buf_put(&out, &sh, sizeof sh);
		(void)symtab_shndx_sec;
	}

	if (fwrite(out.data, 1, out.len, outf) != out.len)
		die("elf: failed to write object file");

	free(out.data);
	free(addrsig.data);
	free(esyms);
	free(xshndx);
	free(strtab.data);
	free(shstrtab.data);
	free(order);
	free(old_to_new);
	macho_free_state();
}
