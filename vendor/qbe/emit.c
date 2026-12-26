#include "all.h"

enum {
	SecText,
	SecData,
	SecBss,
};

/* A name other objects of the program may use but nothing outside it: hidden
 * (ELF) or private extern (Mach-O), so it takes no room in the export trie. */
int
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
emitlnk(char *n, Lnk *l, int s, FILE *f)
{
	static char *sec[2][3] = {
		[0][SecText] = ".text",
		[0][SecData] = ".data",
		[0][SecBss] = ".bss",
		[1][SecText] = ".abort \"unreachable\"",
		[1][SecData] = ".section .tdata,\"awT\"",
		[1][SecBss] = ".section .tbss,\"awT\"",
	};
	char *pfx, *sfx;

	if (l->priv) {
		if (T.apple)
			fputs(".section __TEXT,__qbe_fp,regular,pure_instructions\n", f);
		else if (T.windows)
			fputs(".text\n", f);
		else
			fputs(".section .text,\"ax\",%progbits\n", f);
		if (l->align)
			fprintf(f, ".balign %d\n", l->align);
		fprintf(f, "%d:\n", 990000 + (int)l->priv);
		return;
	}

	pfx = n[0] == '"' ? "" : T.assym;
	sfx = "";
	if (T.apple && l->thread) {
		l->sec = "__DATA";
		l->secf = "__thread_data,thread_local_regular";
		sfx = "$tlv$init";
		fputs(
			".section __DATA,__thread_vars,"
			"thread_local_variables\n",
			f
		);
		fprintf(f, "%s%s:\n", pfx, n);
		fprintf(f,
			"\t.quad __tlv_bootstrap\n"
			"\t.quad 0\n"
			"\t.quad %s%s%s\n\n",
			pfx, n, sfx
		);
	}
	if (l->sec && !l->secf && !l->thread &&
	    (strcmp(l->sec, ".rodata") == 0 || strcmp(l->sec, "\".rodata\"") == 0)) {
		if (T.apple) {
			fputs(".section __TEXT,__const", f);
		} else if (T.windows) {
			if (n[0] != '"' && n[0] != '\0') {
				const char *sel = l->weak ? "discard" : "one_only";
				if (win_seh)
					fprintf(f, ".section .rdata,\"dr\",%s,%s", sel, n);
				else
					fprintf(f, ".section .rdata$%s,\"dr\"\n.linkonce %s", n, sel);
			} else {
				fputs(".section .rdata,\"dr\"", f);
			}
		} else if (n[0] != '"' && n[0] != '\0') {
			fprintf(f, ".section .rodata.%s,\"a\",%%progbits", n);
		} else {
			fputs(".section .rodata", f);
		}
	} else if (l->sec) {
		fprintf(f, ".section %s", l->sec);
		if (l->secf)
			fprintf(f, ",%s", l->secf);
	} else if (!T.apple && !T.windows && !l->thread && n[0] != '"' && n[0] != '\0') {
		if (s == SecText)
			fprintf(f, ".section .text.%s%s,\"ax\",%%progbits",
				pion_is_startup_sym(n) ? "startup." : "", n);
		else if (s == SecData)
			fprintf(f, ".section .data.%s,\"aw\",%%progbits", n);
		else
			fprintf(f, ".section .bss.%s,\"aw\",%%nobits", n);
	} else if (T.windows && !l->thread && n[0] != '"' && n[0] != '\0') {
		const char *sel = l->weak ? "discard" : "one_only";
		if (win_seh) {
			/* MSVC / Clang (`--seh`): emit plain `.text`/`.rdata`/`.data`/`.bss`
			 * COMDAT sections (`one_only,<sym>` or `discard,<sym>` for weak),
			 * matching `clang -ffunction-sections` and `cl /Gy`, so Clang's COFF
			 * writer marks `.pdata`/`.xdata` IMAGE_COMDAT_SELECT_ASSOCIATIVE
			 * without creating one COFF group (`.text$<sym>`) per symbol. */
			if (s == SecText)
				fprintf(f, ".section .text,\"xr\",%s,%s", sel, n);
			else if (s == SecData)
				fprintf(f, ".section .data,\"dw\",%s,%s", sel, n);
			else
				fprintf(f, ".section .bss,\"bw\",%s,%s", sel, n);
		} else {
			if (s == SecText)
				fprintf(f, ".section .text$%s,\"xr\"", n);
			else if (s == SecData)
				fprintf(f, ".section .data$%s,\"dw\"", n);
			else
				fprintf(f, ".section .bss$%s,\"bw\"", n);
			/* MinGW / GNU `as` does not accept the 4-operand COFF
			 * `.section ...,one_only,<sym>` form and uses `.linkonce`. */
			fprintf(f, "\n.linkonce %s", sel);
		}
	} else
		fputs(sec[l->thread != 0][s], f);
	fputc('\n', f);
	if (l->align)
		fprintf(f, ".balign %d\n", l->align);
	if (l->weak) {
		if (T.apple) {
			fprintf(f, ".private_extern %s%s\n", pfx, n);
			fprintf(f, ".globl %s%s\n", pfx, n);
			fprintf(f, ".weak_definition %s%s\n", pfx, n);
		} else if (T.windows) {
			fprintf(f, ".globl %s%s\n", pfx, n);
		} else {
			/* ELF64 STB_WEAK + STV_HIDDEN pairs with per-function `.text.<sym>`
			 * and default `--gc-sections` to reclaim unselected weak copies. */
			fprintf(f, ".weak %s%s\n", pfx, n);
			fprintf(f, ".hidden %s%s\n", pfx, n);
		}
	} else if (l->export) {
		fprintf(f, ".globl %s%s\n", pfx, n);
		if (!T.windows && is_pion_internal_sym(n))
			fprintf(f, T.apple ? ".private_extern %s%s\n" : ".hidden %s%s\n", pfx, n);
	}
	fprintf(f, "%s%s%s:\n", pfx, n, sfx);
}

void
emitfnlnk(char *n, Lnk *l, FILE *f)
{
	emitlnk(n, l, SecText, f);
}

static char **pe_addrsig_list;
static size_t pe_addrsig_n, pe_addrsig_cap;
static size_t *pe_addrsig_ht;
static size_t pe_addrsig_hcap;

void
pe_addrsig_sym(char *n)
{
	uint64_t h;
	size_t idx, mask, nc, i;
	size_t *nht;
	char *dup;
	size_t len;

	if (!(T.windows && win_seh) || !n || n[0] == '\0')
		return;
	h = 14695981039346656037ULL;
	for (const unsigned char *p = (const unsigned char *)n; *p; p++) {
		h ^= *p;
		h *= 1099511628211ULL;
	}
	if (pe_addrsig_n * 2 >= pe_addrsig_hcap) {
		nc = pe_addrsig_hcap ? pe_addrsig_hcap * 2 : 64;
		nht = emalloc(nc * sizeof *nht);
		memset(nht, 0, nc * sizeof *nht);
		mask = nc - 1;
		for (i = 0; i < pe_addrsig_n; i++) {
			uint64_t rh = 14695981039346656037ULL;
			for (const unsigned char *p = (const unsigned char *)pe_addrsig_list[i]; *p; p++) {
				rh ^= *p;
				rh *= 1099511628211ULL;
			}
			idx = (size_t)rh & mask;
			while (nht[idx])
				idx = (idx + 1) & mask;
			nht[idx] = i + 1;
		}
		free(pe_addrsig_ht);
		pe_addrsig_ht = nht;
		pe_addrsig_hcap = nc;
	}
	mask = pe_addrsig_hcap - 1;
	idx = (size_t)h & mask;
	while (pe_addrsig_ht[idx]) {
		if (strcmp(pe_addrsig_list[pe_addrsig_ht[idx] - 1], n) == 0)
			return;
		idx = (idx + 1) & mask;
	}
	if (pe_addrsig_n == pe_addrsig_cap) {
		nc = pe_addrsig_cap ? pe_addrsig_cap * 2 : 32;
		char **nl = emalloc(nc * sizeof *nl);
		if (pe_addrsig_n)
			memcpy(nl, pe_addrsig_list, pe_addrsig_n * sizeof *nl);
		free(pe_addrsig_list);
		pe_addrsig_list = nl;
		pe_addrsig_cap = nc;
	}
	len = strlen(n) + 1;
	dup = emalloc(len);
	memcpy(dup, n, len);
	pe_addrsig_list[pe_addrsig_n] = dup;
	pe_addrsig_ht[idx] = ++pe_addrsig_n;
}

static void
pe_addrsig_reset(void)
{
	for (size_t i = 0; i < pe_addrsig_n; i++)
		free(pe_addrsig_list[i]);
	free(pe_addrsig_list);
	free(pe_addrsig_ht);
	pe_addrsig_list = 0;
	pe_addrsig_ht = 0;
	pe_addrsig_n = 0;
	pe_addrsig_cap = 0;
	pe_addrsig_hcap = 0;
}

/* Weak data that is all zeros is a private common symbol in Mach-O: ld64 of
 * Xcode 16 reports two weak definitions in a zerofill section as duplicates.
 * `zero` is the size, -1 when some of the data is not zero. */
int
macho_dat_is_common(const Lnk *l, int64_t zero)
{
	return l->weak && !l->sec && zero > 0;
}

void
emitdat(Dat *d, FILE *f)
{
	static struct {
		char decl[8];
		int64_t mask;
	} di[] = {
		[DB] = {"\t.byte", 0xffL},
		[DH] = {"\t.short", 0xffffL},
		[DW] = {"\t.int", 0xffffffffL},
		[DL] = {"\t.quad", -1L},
	};
	static int64_t zero;
	char *p;

	switch (d->type) {
	case DStart:
		zero = 0;
		break;
	case DEnd:
		if (d->lnk->common || (T.apple && macho_dat_is_common(d->lnk, zero))) {
			if (zero == -1)
				die("invalid common data definition");
			pe_addrsig_sym(d->name);
			p = d->name[0] == '"' ? "" : T.assym;
			if (d->lnk->weak)
				fprintf(f, ".private_extern %s%s\n", p, d->name);
			fprintf(f, ".comm %s%s,%"PRId64,
				p, d->name, zero);
			/* Mach-O `as` reads the alignment as a power of two. */
			if (d->lnk->align)
				fprintf(f, ",%d", T.apple ? (int)obj_log2_align(d->lnk->align, 15u) : d->lnk->align);
			fputc('\n', f);
		}
		else if (zero != -1) {
			pe_addrsig_sym(d->name);
			emitlnk(d->name, d->lnk, SecBss, f);
			fprintf(f, "\t.fill %"PRId64",1,0\n", zero);
		}
		break;
	case DZ:
		if (zero != -1)
			zero += d->u.num;
		else
			fprintf(f, "\t.fill %"PRId64",1,0\n", d->u.num);
		break;
	default:
		if (zero != -1) {
			pe_addrsig_sym(d->name);
			emitlnk(d->name, d->lnk, SecData, f);
			if (zero > 0)
				fprintf(f, "\t.fill %"PRId64",1,0\n", zero);
			zero = -1;
		}
		if (d->isstr) {
			if (d->type != DB)
				err("strings only supported for 'b' currently");
			fprintf(f, "\t.ascii %s\n", d->u.str);
		}
		else if (d->isref) {
			pe_addrsig_sym(d->u.ref.name);
			p = d->u.ref.name[0] == '"' ? "" : T.assym;
			fprintf(f, "%s %s%s%+"PRId64"\n",
				di[d->type].decl, p, d->u.ref.name,
				d->u.ref.off);
		}
		else {
			fprintf(f, "%s %"PRId64"\n",
				di[d->type].decl,
				d->u.num & di[d->type].mask);
		}
		break;
	}
}

typedef struct Asmbits Asmbits;

struct Asmbits {
	bits n;
	int size;
	Asmbits *link;
};

static Asmbits *stash;

int
stashbits(bits n, int size)
{
	Asmbits **pb, *b;
	int i;

	assert(size == 4 || size == 8 || size == 16);
	for (pb=&stash, i=0; (b=*pb); pb=&b->link, i++)
		if (size <= b->size && b->n == n)
			return i;
	b = emalloc(sizeof *b);
	b->n = n;
	b->size = size;
	b->link = 0;
	*pb = b;
	return i;
}

static void
emitfin(FILE *f, char *sec[3])
{
	Asmbits *b;
	int lg, i;
	union { int32_t i; float f; } u;

	if (!stash)
		return;
	fprintf(f, "/* floating point constants */\n");
	for (lg=4; lg>=2; lg--)
		for (b=stash, i=0; b; b=b->link, i++) {
			if (b->size == (1<<lg)) {
				fprintf(f,
					".section %s\n"
					".p2align %d\n"
					"%sfp%d:",
					sec[lg-2], lg, T.asloc, i
				);
				if (lg == 4)
					fprintf(f,
						"\n\t.quad %"PRId64
						"\n\t.quad 0\n\n",
						(int64_t)b->n);
				else if (lg == 3)
					fprintf(f,
						"\n\t.quad %"PRId64
						" /* %f */\n\n",
						(int64_t)b->n,
						*(double *)&b->n);
				else if (lg == 2) {
					u.i = b->n;
					fprintf(f,
						"\n\t.int %"PRId32
						" /* %f */\n\n",
						u.i, (double)u.f);
				}
			}
		}
	while ((b=stash)) {
		stash = b->link;
		free(b);
	}
}

void
iterstash(void (*cb)(int, bits, int, void *), void *ctx)
{
	Asmbits *b;
	int lg, i;

	if (!stash)
		return;
	for (lg=4; lg>=2; lg--)
		for (b=stash, i=0; b; b=b->link, i++)
			if (b->size == (1<<lg))
				cb(i, b->n, b->size, ctx);
	while ((b=stash)) {
		stash = b->link;
		free(b);
	}
}

void
elf_emitfin(FILE *f)
{
	static char *sec[3] = { ".rodata", ".rodata", ".rodata" };

	emitfin(f ,sec);
	fprintf(f, ".section .note.GNU-stack,\"\",@progbits\n");
}

void
elf_emitfnfin(char *fn, FILE *f)
{
	fprintf(f, ".type %s, @function\n", fn);
	fprintf(f, ".size %s, .-%s\n", fn, fn);
}

void
macho_emitfin(FILE *f)
{
	static char *sec[3] = {
		"__TEXT,__literal4,4byte_literals",
		"__TEXT,__literal8,8byte_literals",
		"__TEXT,__literal16,16byte_literals",
	};

	emitfin(f, sec);
	fputs(".subsections_via_symbols\n", f);
}

void
pe_emitfin(FILE *f)
{
	static char *sec[3] = { ".rodata", ".rodata", ".rodata" };
	size_t i;

	emitfin(f, sec);
	if (win_seh) {
		/* Always emit `.addrsig` (even when empty) so `lld-link /OPT:SAFEICF`
		 * treats this object as addrsig-annotated instead of failing closed. */
		fputs(".addrsig\n", f);
		for (i = 0; i < pe_addrsig_n; i++) {
			char *n = pe_addrsig_list[i];
			fprintf(f, ".addrsig_sym %s%s\n", n[0] == '"' ? "" : T.assym, n);
		}
	}
	pe_addrsig_reset();
}

static uint32_t *file;
static uint nfile;
static uint curfile;

void
emitdbgfile(char *fn, FILE *f)
{
	uint32_t id;
	uint n;

	id = intern(fn);
	for (n=0; n<nfile; n++)
		if (file[n] == id) {
			/* gas requires positive
			 * file numbers */
			curfile = n + 1;
			return;
		}
	if (!file)
		file = vnew(0, sizeof *file, PHeap);
	vgrow(&file, ++nfile);
	file[nfile-1] = id;
	curfile = nfile;
	fprintf(f, ".file %u %s\n", curfile, fn);
}

void
emitdbgloc(uint line, uint col, FILE *f)
{
	if (col != 0)
		fprintf(f, "\t.loc %u %u %u\n", curfile, line, col);
	else
		fprintf(f, "\t.loc %u %u\n", curfile, line);
}

void
emit_reset(void)
{
	Asmbits *b;

	while ((b = stash)) {
		stash = b->link;
		free(b);
	}
	if (file) {
		vfree(file);
		file = 0;
	}
	nfile = 0;
	curfile = 0;
	pe_addrsig_reset();
}

/* ---- Shared direct object-writer helpers & ELF64 / PE-COFF serializers ---- */

void
obj_buf_reserve_slow(ObjBuf *b, size_t extra)
{
	if (extra > SIZE_MAX - b->len)
		die("obj: buffer size overflow");
	size_t need = b->len + extra;
	size_t ncap = b->cap ? b->cap : 256;
	while (ncap < need)
		ncap = ncap > SIZE_MAX / 2 ? need : ncap * 2;
	b->data = realloc(b->data, ncap);
	if (!b->data)
		die("obj: out of memory");
	b->cap = ncap;
}

void
obj_buf_put(ObjBuf *b, const void *src, size_t n)
{
	if (n == 0)
		return;
	obj_buf_reserve(b, n);
	memcpy(b->data + b->len, src, n);
	b->len += n;
}

void
obj_buf_put_zeros(ObjBuf *b, size_t n)
{
	if (n == 0)
		return;
	obj_buf_reserve(b, n);
	memset(b->data + b->len, 0, n);
	b->len += n;
}

uint32_t
obj_log2_align(uint64_t a, uint32_t max_lg)
{
	uint32_t lg = 0;
	while ((1ULL << lg) < a && lg < max_lg)
		lg++;
	return lg;
}

uint32_t
obj_fnv1a(const char *s)
{
	uint32_t h = 2166136261u;
	for (; *s; s++) {
		h ^= (uint8_t)*s;
		h *= 16777619u;
	}
	return h;
}

uint32_t
obj_strtab_add(ObjBuf *st, const char *s)
{
	uint32_t off = (uint32_t)st->len;
	obj_buf_put(st, s, strlen(s) + 1);
	return off;
}

void
obj_uleb128(ObjBuf *b, uint32_t v)
{
	do {
		uint8_t c = (uint8_t)(v & 0x7fu);
		v >>= 7;
		obj_buf_put_u8(b, v ? (uint8_t)(c | 0x80u) : c);
	} while (v);
}

/* Compiler-generated, unnamed string literals in the source language. */
int
obj_is_literal_label(const char *name)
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

/* A string literal shared across objects by content: `pion_str_h<32 hex>_hdr`. */
int
obj_is_weak_str_name(const char *name)
{
	return strncmp(name, "pion_str_h", 10) == 0 &&
		strspn(name + 10, "0123456789abcdef") == 32 && strcmp(name + 42, "_hdr") == 0;
}

int
obj_is_weak_str(const ObjSym *e)
{
	return e->defined && e->is_weak && e->st_type == STT_OBJECT && obj_is_weak_str_name(e->name);
}

void
obj_emit_ascii_str(ObjBuf *b, const char *s)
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
			case 'n':  obj_buf_put_u8(b, '\n'); p++; break;
			case 't':  obj_buf_put_u8(b, '\t'); p++; break;
			case 'r':  obj_buf_put_u8(b, '\r'); p++; break;
			case 'b':  obj_buf_put_u8(b, '\b'); p++; break;
			case 'f':  obj_buf_put_u8(b, '\f'); p++; break;
			case 'v':  obj_buf_put_u8(b, '\v'); p++; break;
			case 'a':  obj_buf_put_u8(b, '\a'); p++; break;
			case '\\': obj_buf_put_u8(b, '\\'); p++; break;
			case '"':  obj_buf_put_u8(b, '"');  p++; break;
			case '\'': obj_buf_put_u8(b, '\''); p++; break;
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
				obj_buf_put_u8(b, (uint8_t)v);
				break;
			}
			default:
				if (*p >= '0' && *p <= '7') {
					uint32_t v = 0;
					for (int d = 0; d < 3 && p < end && *p >= '0' && *p <= '7'; d++, p++)
						v = (v << 3) | (uint32_t)(*p - '0');
					obj_buf_put_u8(b, (uint8_t)v);
				} else {
					obj_buf_put_u8(b, (uint8_t)*p++);
				}
				break;
			}
		} else {
			obj_buf_put_u8(b, (uint8_t)*p++);
		}
	}
}

void
obj_coff_encode_name8(const char *name, uint8_t out[8], ObjBuf *strtab, int is_sec)
{
	size_t len = strlen(name);
	memset(out, 0, 8);
	if (len <= 8) {
		memcpy(out, name, len);
		return;
	}
	uint32_t off = (uint32_t)strtab->len;
	obj_buf_put(strtab, name, len + 1);
	if (is_sec) {
		if (off > 9999999u)
			die("coff: string table offset exceeds section header /offset limit");
		char tmp[16];
		int n = snprintf(tmp, sizeof tmp, "/%u", off);
		memcpy(out, tmp, (size_t)(n <= 8 ? n : 8));
	} else {
		obj_patch_u32(out + 4, off);
	}
}

void
obj_coff_emit_sym(ObjBuf *sb, int is_bigobj, const uint8_t name8[8], uint32_t val,
	int32_t sec_num, uint16_t type, uint8_t scl, uint8_t naux)
{
	obj_buf_put(sb, name8, 8);
	obj_buf_put_u32(sb, val);
	if (is_bigobj)
		obj_buf_put_u32(sb, (uint32_t)sec_num);
	else
		obj_buf_put_u16(sb, (uint16_t)(int16_t)sec_num);
	obj_buf_put_u16(sb, type);
	obj_buf_put_u8(sb, scl);
	obj_buf_put_u8(sb, naux);
}

void
obj_coff_emit_aux_sec(ObjBuf *sb, int is_bigobj, uint32_t length, uint16_t nrel,
	uint32_t cksum, uint32_t assoc_sec_1based, uint8_t sel)
{
	obj_buf_put_u32(sb, length);
	obj_buf_put_u16(sb, nrel);
	obj_buf_put_u16(sb, 0);
	obj_buf_put_u32(sb, cksum);
	obj_buf_put_u16(sb, (uint16_t)(assoc_sec_1based & 0xffffu));
	obj_buf_put_u8(sb, sel);
	obj_buf_put_u8(sb, 0);
	obj_buf_put_u16(sb, is_bigobj ? (uint16_t)((assoc_sec_1based >> 16) & 0xffffu) : 0u);
	if (is_bigobj)
		obj_buf_put_u16(sb, 0);
}

static void
elf_set_shndx(Elf64_Sym *es, uint32_t *xshndx, uint32_t out_idx, uint32_t sidx)
{
	if (sidx >= SHN_LORESERVE) {
		es->st_shndx = SHN_XINDEX;
		xshndx[out_idx] = sidx;
	} else {
		es->st_shndx = (uint16_t)sidx;
	}
}

/* Move the shared string literals into one SHF_MERGE section per entry size, so
 * the linker folds equal contents without a global name per literal. An entry
 * is the whole object, zero padded: its header holds the byte length, so two
 * different strings never pad to equal bytes. References keep a named local
 * symbol (`.L`, dropped at link): with a section symbol the linker would take
 * the addend for the entry. One entry size per 8 bytes, as the literals were
 * aligned anyway; each size costs a linker pass, so the few longer literals
 * stay weak. */
enum { StrEntMax = 128, NStrEnt = StrEntMax / 8 };

static void
elf_pool_strs(ObjSec *secs, ObjSym *syms, size_t nsyms, ObjBuf pool[NStrEnt])
{
	ObjSec *into[NStrEnt] = { 0 };
	for (ObjSym *e = syms; e < &syms[nsyms]; e++) {
		if (!obj_is_weak_str(e))
			continue;
		ObjSec *s = &secs[e->sec_idx];
		if ((s->flags & (SHF_WRITE | SHF_EXECINSTR)) || !s->size || s->size > StrEntMax ||
		    s->nrelocs || s->align != 8 || e->value != 0 ||
		    e->size != s->size || s->buf->len != s->size)
			continue;
		size_t c = (s->size - 1) / 8, ent = (c + 1) * 8;
		e->value = pool[c].len;
		obj_buf_put(&pool[c], s->buf->data, s->buf->len);
		obj_buf_put_zeros(&pool[c], ent - s->size);
		s->size = 0;
		s->has_sym = 0;
		if (!into[c]) {
			into[c] = s;
			s->name = ".rodata.pion_str";
			s->buf = &pool[c];
			s->flags |= SHF_MERGE;
			s->entsize = ent;
		}
		into[c]->size = pool[c].len;
		e->sec_idx = (int)(into[c] - secs);
		e->is_weak = 0;
		e->name = ".L";
	}
}

void
obj_elf_finish(FILE *outf, uint16_t e_machine, int text_sec_idx, int use_map_syms,
	uint32_t call_reloc1, uint32_t call_reloc2,
	ObjSec *secs, size_t nsecs, ObjSym *syms, size_t nsyms)
{
	ObjBuf pool[NStrEnt] = { { 0 } };
	elf_pool_strs(secs, syms, nsyms, pool);

	typedef struct {
		uint32_t out_shndx;
		uint32_t sh_name_off;
		uint32_t rela_sh_name_off;
		uint64_t fileoff;
		uint64_t rela_fileoff;
	} ElfLay;

	ElfLay *lay = calloc(nsecs ? nsecs : 1, sizeof *lay);
	if (!lay)
		die("elf: out of memory");

	ObjBuf shstrtab = { 0 };
	obj_buf_put_u8(&shstrtab, 0);

	/* 0: NULL, 1..: active content sections, .note.GNU-stack, .rela.*,
	 * .symtab, .strtab, .shstrtab, .llvm_addrsig, optional .symtab_shndx. */
	uint32_t shndx = 1;
	for (size_t i = 0; i < nsecs; i++) {
		const ObjSec *s = &secs[i];
		if (s->size > 0 || s->has_sym || (int)i == text_sec_idx) {
			lay[i].out_shndx = shndx++;
			if (s->nrelocs > 0) {
				lay[i].rela_sh_name_off = (uint32_t)shstrtab.len;
				obj_buf_put(&shstrtab, ".rela", 5);
			}
			lay[i].sh_name_off = obj_strtab_add(&shstrtab, s->name);
		}
	}

	shndx++; /* .note.GNU-stack */
	uint32_t gnu_stack_name = obj_strtab_add(&shstrtab, ".note.GNU-stack");
	for (size_t i = 0; i < nsecs; i++)
		if (lay[i].out_shndx && secs[i].nrelocs > 0)
			shndx++;
	uint32_t symtab_shndx = shndx++;
	uint32_t symtab_name = obj_strtab_add(&shstrtab, ".symtab");
	uint32_t strtab_shndx = shndx++;
	uint32_t strtab_name = obj_strtab_add(&shstrtab, ".strtab");
	uint32_t shstrtab_shndx = shndx++;
	uint32_t shstrtab_name = obj_strtab_add(&shstrtab, ".shstrtab");
	shndx++; /* .llvm_addrsig */
	uint32_t addrsig_name = obj_strtab_add(&shstrtab, ".llvm_addrsig");
	int need_xindex = (shndx >= SHN_LORESERVE);
	uint32_t symtab_shndx_name = 0;
	if (need_xindex) {
		shndx++;
		symtab_shndx_name = obj_strtab_add(&shstrtab, ".symtab_shndx");
	}
	uint32_t total_shnum = shndx;

	/* Emit $x at offset 0 of each non-empty exec section and $d/$x around
	 * inline jump tables so lld's --fix-cortex-a53-843419 (default on Android
	 * NDK) and objdump/perf classify code vs jump-table data accurately. */
	uint32_t n_map_syms = 0;
	if (use_map_syms) {
		for (size_t i = 0; i < nsecs; i++) {
			const ObjSec *s = &secs[i];
			if (!lay[i].out_shndx || !(s->flags & SHF_EXECINSTR) || s->size == 0)
				continue;
			n_map_syms++; /* $x at offset 0 */
			for (size_t k = 0; k < s->nmaps; k++)
				if (s->maps[k].offset < s->size)
					n_map_syms++;
		}
	}

	uint32_t *order = emalloc((nsyms ? nsyms : 1) * sizeof *order);
	uint32_t *old_to_new = emalloc((nsyms ? nsyms : 1) * sizeof *old_to_new);
	uint32_t nlocal = 0, pos = 0;

	/* Head locals with a fixed STT_FILE "pion" so GNU ld never names locals
	 * after CAS-keyed object filenames. */
	uint32_t fsym = n_map_syms > 0 ? 1u : 0u;
	for (size_t i = 0; i < nsyms; i++)
		if (syms[i].defined && !obj_sym_is_global(&syms[i]))
			fsym = 1;
	uint32_t base = 1u + fsym;

	for (size_t i = 0; i < nsyms; i++) {
		if (syms[i].defined && !obj_sym_is_global(&syms[i])) {
			old_to_new[i] = base + pos;
			order[pos++] = (uint32_t)i;
			nlocal++;
		}
	}
	for (size_t i = 0; i < nsyms; i++) {
		if (syms[i].defined && obj_sym_is_global(&syms[i])) {
			old_to_new[i] = base + pos + n_map_syms;
			order[pos++] = (uint32_t)i;
		}
	}
	for (size_t i = 0; i < nsyms; i++) {
		if (!syms[i].defined) {
			old_to_new[i] = base + pos + n_map_syms;
			order[pos++] = (uint32_t)i;
		}
	}

	uint32_t total_syms = base + pos + n_map_syms;
	uint32_t first_global = base + nlocal + n_map_syms;

	ObjBuf strtab = { 0 };
	obj_buf_put_u8(&strtab, 0);

	Elf64_Sym *esyms = calloc(total_syms, sizeof *esyms);
	uint32_t *xshndx = need_xindex ? calloc(total_syms, sizeof *xshndx) : 0;
	if (!esyms || (need_xindex && !xshndx))
		die("elf: out of memory");
	if (fsym) {
		esyms[1].st_name = obj_strtab_add(&strtab, "pion");
		esyms[1].st_info = ELF64_ST_INFO(STB_LOCAL, STT_FILE);
		esyms[1].st_shndx = SHN_ABS;
	}

	for (uint32_t ni = 0; ni < pos; ni++) {
		const ObjSym *e = &syms[order[ni]];
		uint32_t out_idx = (ni < nlocal) ? (base + ni) : (base + ni + n_map_syms);
		Elf64_Sym *es = &esyms[out_idx];
		if (e->defined && !obj_sym_is_global(e) && !e->keep_name && e->st_type == STT_OBJECT &&
		    !secs[e->sec_idx].is_nobits && secs[e->sec_idx].private_literal &&
		    e->value == 0 && e->size == secs[e->sec_idx].size) {
			es->st_info = ELF64_ST_INFO(STB_LOCAL, STT_SECTION);
			elf_set_shndx(es, xshndx, out_idx, lay[e->sec_idx].out_shndx);
			continue;
		}
		es->st_name = obj_strtab_add(&strtab, e->name);
		if (e->defined) {
			uint8_t bind = e->is_weak ? STB_WEAK : (e->is_export ? STB_GLOBAL : STB_LOCAL);
			es->st_info = ELF64_ST_INFO(bind, e->st_type);
			if (e->is_weak || (e->is_export && is_pion_internal_sym(e->name)))
				es->st_other = STV_HIDDEN;
			elf_set_shndx(es, xshndx, out_idx, lay[e->sec_idx].out_shndx);
			es->st_value = e->value;
			es->st_size = e->size;
		} else if (e->is_common) {
			es->st_info = ELF64_ST_INFO(STB_GLOBAL, e->st_type ? e->st_type : STT_OBJECT);
			es->st_shndx = SHN_COMMON;
			es->st_value = e->value;
			es->st_size = e->size;
		} else {
			es->st_info = ELF64_ST_INFO(STB_GLOBAL, STT_NOTYPE);
			es->st_shndx = SHN_UNDEF;
		}
	}

	if (n_map_syms > 0) {
		uint32_t map_x_name = obj_strtab_add(&strtab, "$x");
		uint32_t map_d_name = 0;
		uint32_t mi = base + nlocal;
		for (size_t i = 0; i < nsecs; i++) {
			const ObjSec *s = &secs[i];
			if (!lay[i].out_shndx || !(s->flags & SHF_EXECINSTR) || s->size == 0)
				continue;
			uint32_t sidx = lay[i].out_shndx;
			Elf64_Sym *es = &esyms[mi];
			es->st_name = map_x_name;
			es->st_info = ELF64_ST_INFO(STB_LOCAL, STT_NOTYPE);
			elf_set_shndx(es, xshndx, mi, sidx);
			mi++;
			for (size_t k = 0; k < s->nmaps; k++) {
				if (s->maps[k].offset >= s->size)
					continue;
				if (s->maps[k].is_data && map_d_name == 0)
					map_d_name = obj_strtab_add(&strtab, "$d");
				es = &esyms[mi];
				es->st_name = s->maps[k].is_data ? map_d_name : map_x_name;
				es->st_info = ELF64_ST_INFO(STB_LOCAL, STT_NOTYPE);
				elf_set_shndx(es, xshndx, mi, sidx);
				es->st_value = s->maps[k].offset;
				mi++;
			}
		}
		assert(mi == first_global);
	}

	/* SHT_LLVM_ADDRSIG (ULEB128 .symtab indices): marks non-exec defined
	 * symbols and non-call reloc targets so data/literals and address-taken
	 * functions keep distinct addresses under physical_equal, while lld/mold
	 * --icf=safe may fold call-only code. SHF_EXCLUDE drops it from images. */
	ObjBuf addrsig = { 0 };
	{
		uint8_t *sec_exec = calloc(total_shnum, 1);
		uint8_t *sig = calloc(total_syms, 1);
		if (!sec_exec || !sig)
			die("elf: out of memory");
		for (size_t i = 0; i < nsecs; i++) {
			const ObjSec *s = &secs[i];
			if (!lay[i].out_shndx)
				continue;
			if (s->flags & SHF_EXECINSTR)
				sec_exec[lay[i].out_shndx] = 1;
			for (size_t r = 0; r < s->nrelocs; r++) {
				uint32_t rt = s->relocs[r].type;
				if (rt != call_reloc1 && rt != call_reloc2)
					sig[old_to_new[s->relocs[r].sym_idx]] = 1;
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
			if (sig[k])
				obj_uleb128(&addrsig, k);
		}
		free(sig);
		free(sec_exec);
	}

	uint64_t file_pos = sizeof(Elf64_Ehdr);
	for (size_t i = 0; i < nsecs; i++) {
		const ObjSec *s = &secs[i];
		if (!lay[i].out_shndx)
			continue;
		if (s->is_nobits) {
			lay[i].fileoff = file_pos;
		} else {
			file_pos = obj_align_up(file_pos, s->align ? s->align : 1);
			lay[i].fileoff = file_pos;
			file_pos += s->buf ? s->buf->len : 0;
		}
	}
	uint64_t gnu_stack_off = file_pos;
	for (size_t i = 0; i < nsecs; i++) {
		if (!lay[i].out_shndx || secs[i].nrelocs == 0)
			continue;
		file_pos = obj_align_up(file_pos, 8);
		lay[i].rela_fileoff = file_pos;
		file_pos += (uint64_t)secs[i].nrelocs * sizeof(Elf64_Rela);
	}
	file_pos = obj_align_up(file_pos, 8);
	uint64_t symtab_off = file_pos;
	file_pos += (uint64_t)total_syms * sizeof(Elf64_Sym);
	uint64_t strtab_off = file_pos;
	file_pos += strtab.len;
	uint64_t shstrtab_off = file_pos;
	file_pos += shstrtab.len;
	uint64_t xshndx_off = 0;
	if (need_xindex) {
		file_pos = obj_align_up(file_pos, 4);
		xshndx_off = file_pos;
		file_pos += (uint64_t)total_syms * sizeof(uint32_t);
	}
	uint64_t addrsig_off = file_pos;
	file_pos += addrsig.len;
	file_pos = obj_align_up(file_pos, 8);
	uint64_t shoff = file_pos;
	uint64_t total_file_size = shoff + (uint64_t)total_shnum * sizeof(Elf64_Shdr);

	ObjBuf out = { 0 };
	obj_buf_reserve(&out, (size_t)total_file_size);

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
	ehdr.e_machine = e_machine;
	ehdr.e_version = EV_CURRENT;
	ehdr.e_shoff = shoff;
	ehdr.e_ehsize = sizeof(Elf64_Ehdr);
	ehdr.e_shentsize = sizeof(Elf64_Shdr);
	ehdr.e_shnum = (total_shnum >= SHN_LORESERVE) ? 0u : (uint16_t)total_shnum;
	ehdr.e_shstrndx = (shstrtab_shndx >= SHN_LORESERVE) ? SHN_XINDEX : (uint16_t)shstrtab_shndx;
	obj_buf_put(&out, &ehdr, sizeof ehdr);

	for (size_t i = 0; i < nsecs; i++) {
		const ObjSec *s = &secs[i];
		if (!lay[i].out_shndx || s->is_nobits)
			continue;
		if (out.len < lay[i].fileoff)
			obj_buf_put_zeros(&out, (size_t)(lay[i].fileoff - out.len));
		if (s->buf && s->buf->len)
			obj_buf_put(&out, s->buf->data, s->buf->len);
	}
	for (size_t i = 0; i < nsecs; i++) {
		const ObjSec *s = &secs[i];
		if (!lay[i].out_shndx || s->nrelocs == 0)
			continue;
		if (out.len < lay[i].rela_fileoff)
			obj_buf_put_zeros(&out, (size_t)(lay[i].rela_fileoff - out.len));
		for (size_t r = 0; r < s->nrelocs; r++) {
			const ObjReloc *rel = &s->relocs[r];
			Elf64_Rela er;
			er.r_offset = rel->offset;
			er.r_info = ELF64_R_INFO(old_to_new[rel->sym_idx], rel->type);
			er.r_addend = rel->addend;
			obj_buf_put(&out, &er, sizeof er);
		}
	}

	if (out.len < symtab_off)
		obj_buf_put_zeros(&out, (size_t)(symtab_off - out.len));
	obj_buf_put(&out, esyms, (size_t)total_syms * sizeof(Elf64_Sym));
	obj_buf_put(&out, strtab.data, strtab.len);
	obj_buf_put(&out, shstrtab.data, shstrtab.len);
	if (need_xindex) {
		if (out.len < xshndx_off)
			obj_buf_put_zeros(&out, (size_t)(xshndx_off - out.len));
		obj_buf_put(&out, xshndx, (size_t)total_syms * sizeof(uint32_t));
	}
	if (addrsig.len)
		obj_buf_put(&out, addrsig.data, addrsig.len);
	if (out.len < shoff)
		obj_buf_put_zeros(&out, (size_t)(shoff - out.len));

	Elf64_Shdr sh;
	memset(&sh, 0, sizeof sh);
	if (total_shnum >= SHN_LORESERVE)
		sh.sh_size = total_shnum;
	if (shstrtab_shndx >= SHN_LORESERVE)
		sh.sh_link = shstrtab_shndx;
	obj_buf_put(&out, &sh, sizeof sh);

	for (size_t i = 0; i < nsecs; i++) {
		const ObjSec *s = &secs[i];
		if (!lay[i].out_shndx)
			continue;
		memset(&sh, 0, sizeof sh);
		sh.sh_name = lay[i].sh_name_off;
		sh.sh_type = s->sh_type;
		sh.sh_flags = s->flags;
		sh.sh_offset = lay[i].fileoff;
		sh.sh_size = s->size;
		sh.sh_addralign = s->align ? s->align : 1;
		sh.sh_entsize = s->entsize;
		obj_buf_put(&out, &sh, sizeof sh);
	}

	memset(&sh, 0, sizeof sh);
	sh.sh_name = gnu_stack_name;
	sh.sh_type = SHT_PROGBITS;
	sh.sh_offset = gnu_stack_off;
	sh.sh_addralign = 1;
	obj_buf_put(&out, &sh, sizeof sh);

	for (size_t i = 0; i < nsecs; i++) {
		const ObjSec *s = &secs[i];
		if (!lay[i].out_shndx || s->nrelocs == 0)
			continue;
		memset(&sh, 0, sizeof sh);
		sh.sh_name = lay[i].rela_sh_name_off;
		sh.sh_type = SHT_RELA;
		sh.sh_flags = SHF_INFO_LINK;
		sh.sh_offset = lay[i].rela_fileoff;
		sh.sh_size = (uint64_t)s->nrelocs * sizeof(Elf64_Rela);
		sh.sh_link = symtab_shndx;
		sh.sh_info = lay[i].out_shndx;
		sh.sh_addralign = 8;
		sh.sh_entsize = sizeof(Elf64_Rela);
		obj_buf_put(&out, &sh, sizeof sh);
	}

	memset(&sh, 0, sizeof sh);
	sh.sh_name = symtab_name;
	sh.sh_type = SHT_SYMTAB;
	sh.sh_offset = symtab_off;
	sh.sh_size = (uint64_t)total_syms * sizeof(Elf64_Sym);
	sh.sh_link = strtab_shndx;
	sh.sh_info = first_global;
	sh.sh_addralign = 8;
	sh.sh_entsize = sizeof(Elf64_Sym);
	obj_buf_put(&out, &sh, sizeof sh);

	memset(&sh, 0, sizeof sh);
	sh.sh_name = strtab_name;
	sh.sh_type = SHT_STRTAB;
	sh.sh_offset = strtab_off;
	sh.sh_size = strtab.len;
	sh.sh_addralign = 1;
	obj_buf_put(&out, &sh, sizeof sh);

	memset(&sh, 0, sizeof sh);
	sh.sh_name = shstrtab_name;
	sh.sh_type = SHT_STRTAB;
	sh.sh_offset = shstrtab_off;
	sh.sh_size = shstrtab.len;
	sh.sh_addralign = 1;
	obj_buf_put(&out, &sh, sizeof sh);

	memset(&sh, 0, sizeof sh);
	sh.sh_name = addrsig_name;
	sh.sh_type = SHT_LLVM_ADDRSIG;
	sh.sh_flags = SHF_EXCLUDE;
	sh.sh_offset = addrsig_off;
	sh.sh_size = addrsig.len;
	sh.sh_link = symtab_shndx;
	sh.sh_addralign = 1;
	obj_buf_put(&out, &sh, sizeof sh);

	if (need_xindex) {
		memset(&sh, 0, sizeof sh);
		sh.sh_name = symtab_shndx_name;
		sh.sh_type = SHT_SYMTAB_SHNDX;
		sh.sh_offset = xshndx_off;
		sh.sh_size = (uint64_t)total_syms * sizeof(uint32_t);
		sh.sh_link = symtab_shndx;
		sh.sh_addralign = 4;
		sh.sh_entsize = sizeof(uint32_t);
		obj_buf_put(&out, &sh, sizeof sh);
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
	free(lay);
	for (int c = 0; c < NStrEnt; c++)
		free(pool[c].data);
}

static void
coff_emit_sym_ent(ObjBuf *sym_buf, int is_bigobj, const ObjSym *e,
	int32_t sec_num, ObjBuf *strtab, uint32_t *lit_seq)
{
	uint8_t name8[8];
	const char *cname = e->name;
	char lbuf[32];
	if (obj_is_weak_str(e)) {
		/* COMDAT needs a global name: `.s` + the 128-bit key, 6 bits a digit. */
		static const char dig[] =
			"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz$_";
		char *p = lbuf;
		uint32_t acc = 0, bits = 0;
		*p++ = '.';
		*p++ = 's';
		for (const char *h = e->name + 10; h < e->name + 42; h++) {
			acc = acc << 4 | (uint32_t)(*h <= '9' ? *h - '0' : *h - 'a' + 10);
			for (bits += 4; bits >= 6; bits -= 6)
				*p++ = dig[acc >> (bits - 6) & 63];
		}
		*p++ = dig[acc << (6 - bits) & 63];
		*p = 0;
		cname = lbuf;
	} else if (sec_num != 0 && !obj_sym_is_global(e) && e->st_type == STT_OBJECT &&
	    obj_is_literal_label(e->name)) {
		snprintf(lbuf, sizeof lbuf, ".L%u", (*lit_seq)++);
		cname = lbuf;
	}
	obj_coff_encode_name8(cname, name8, strtab, 0);
	if (sec_num != 0) {
		obj_coff_emit_sym(sym_buf, is_bigobj, name8, (uint32_t)e->value, sec_num,
			e->st_type == STT_FUNC ? IMAGE_SYM_DTYPE_FUNCTION : 0u,
			obj_sym_is_global(e) ? IMAGE_SYM_CLASS_EXTERNAL : IMAGE_SYM_CLASS_STATIC, 0);
	} else if (e->is_common) {
		obj_coff_emit_sym(sym_buf, is_bigobj, name8, (uint32_t)e->size, 0,
			0, IMAGE_SYM_CLASS_EXTERNAL, 0);
	} else {
		obj_coff_emit_sym(sym_buf, is_bigobj, name8, 0, 0,
			0, IMAGE_SYM_CLASS_EXTERNAL, 0);
	}
}

void
obj_coff_finish(FILE *outf, uint16_t machine, uint32_t call_reloc_type, int addrsig_sec_idx,
	const ObjSec *secs, size_t nsecs, const ObjSym *syms, size_t nsyms)
{
	typedef struct {
		uint32_t sec_sym_out;
		uint64_t fileoff;
		uint64_t reloff;
	} CoffLay;

	uint32_t n_active = (uint32_t)nsecs;
	int is_bigobj = (n_active > COFF_MAX_STD_SECTIONS);
	CoffLay *lay = calloc(nsecs ? nsecs : 1, sizeof *lay);
	if (!lay)
		die("coff: out of memory");

	ObjBuf strtab = { 0 };
	obj_buf_put_u32(&strtab, 4);

	uint8_t (*sec_names)[8] = emalloc((nsecs ? nsecs : 1) * sizeof *sec_names);
	for (size_t i = 0; i < nsecs; i++)
		obj_coff_encode_name8(secs[i].name, sec_names[i], &strtab, 1);

	uint32_t *sym_to_coff = emalloc((nsyms ? nsyms : 1) * sizeof *sym_to_coff);
	for (size_t i = 0; i < nsyms; i++)
		sym_to_coff[i] = UINT32_MAX;

	ObjBuf sym_buf = { 0 };
	uint32_t n_coff_syms = 0;
	uint32_t lit_seq = 0;
	size_t addrsig_aux_off = 0;

	/* Step A: section symbol + aux for every section, with primary COMDAT symbol right after. */
	for (size_t i = 0; i < nsecs; i++) {
		const ObjSec *s = &secs[i];
		uint32_t shndx = (uint32_t)(i + 1);
		uint8_t sname8[8];
		obj_coff_encode_name8(s->name, sname8, &strtab, 0);

		lay[i].sec_sym_out = n_coff_syms;
		obj_coff_emit_sym(&sym_buf, is_bigobj, sname8, 0, (int32_t)shndx, 0,
			IMAGE_SYM_CLASS_STATIC, 1);
		n_coff_syms++;

		int is_primary_comdat = (s->comdat_sel == IMAGE_COMDAT_SELECT_NODUPLICATES ||
			s->comdat_sel == IMAGE_COMDAT_SELECT_ANY);
		uint32_t aux_num = 0;
		if (s->comdat_sel == IMAGE_COMDAT_SELECT_ASSOCIATIVE)
			aux_num = (uint32_t)(s->assoc_sec + 1);
		else if (is_primary_comdat)
			aux_num = shndx;
		uint16_t aux_nrel = s->nrelocs >= 0xffffu ? 0xffffu : (uint16_t)s->nrelocs;
		if ((int)i == addrsig_sec_idx)
			addrsig_aux_off = sym_buf.len;
		obj_coff_emit_aux_sec(&sym_buf, is_bigobj, (uint32_t)s->size, aux_nrel, 0,
			aux_num, s->comdat_sel);
		n_coff_syms++;

		if (is_primary_comdat && s->comdat_sym >= 0) {
			uint32_t si = (uint32_t)s->comdat_sym;
			sym_to_coff[si] = n_coff_syms++;
			coff_emit_sym_ent(&sym_buf, is_bigobj, &syms[si], (int32_t)shndx,
				&strtab, &lit_seq);
		}
	}

	/* Step B: remaining defined, common, and undefined external symbols. */
	for (size_t i = 0; i < nsyms; i++) {
		if (sym_to_coff[i] != UINT32_MAX)
			continue;
		const ObjSym *e = &syms[i];
		sym_to_coff[i] = n_coff_syms++;
		coff_emit_sym_ent(&sym_buf, is_bigobj, e,
			e->defined ? (int32_t)(e->sec_idx + 1) : 0, &strtab, &lit_seq);
	}

	ObjBuf addrsig = { 0 };
	if (addrsig_sec_idx >= 0) {
		uint8_t *sig = calloc(nsyms ? nsyms : 1, 1);
		if (!sig)
			die("coff: out of memory");
		for (size_t i = 0; i < nsecs; i++) {
			const ObjSec *s = &secs[i];
			for (size_t r = 0; r < s->nrelocs; r++) {
				const ObjReloc *rel = &s->relocs[r];
				if (rel->is_extern && !rel->is_direct_call && rel->type != call_reloc_type)
					sig[rel->sym_idx] = 1;
			}
		}
		for (size_t i = 0; i < nsyms; i++) {
			const ObjSym *e = &syms[i];
			if (e->defined) {
				if (!(secs[e->sec_idx].flags & IMAGE_SCN_MEM_EXECUTE))
					sig[i] = 1;
			} else if (e->is_common) {
				sig[i] = 1;
			}
			if (sig[i])
				obj_uleb128(&addrsig, sym_to_coff[i]);
		}
		free(sig);
		obj_patch_u32(sym_buf.data + addrsig_aux_off, (uint32_t)addrsig.len);
	}

	obj_patch_u32(strtab.data, (uint32_t)strtab.len);

	uint64_t hdr_size = is_bigobj ? 56ULL : 20ULL;
	uint64_t file_pos = hdr_size + (uint64_t)n_active * 40ULL;
	for (size_t i = 0; i < nsecs; i++) {
		const ObjSec *s = &secs[i];
		const ObjBuf *b = ((int)i == addrsig_sec_idx) ? &addrsig : s->buf;
		if (!s->is_nobits && b && b->len > 0) {
			file_pos = obj_align_up(file_pos, 4);
			lay[i].fileoff = file_pos;
			file_pos += b->len;
		}
		if (s->nrelocs > 0) {
			file_pos = obj_align_up(file_pos, 4);
			lay[i].reloff = file_pos;
			size_t n_emit = s->nrelocs + (s->nrelocs >= 0xffffu ? 1u : 0u);
			file_pos += (uint64_t)n_emit * 10ULL;
		}
	}
	file_pos = obj_align_up(file_pos, 4);
	uint32_t ptr_sym = (uint32_t)file_pos;
	if (file_pos + sym_buf.len + strtab.len > 0xffffffffULL)
		die("coff: object file exceeds 4GB COFF offset limit");

	ObjBuf out = { 0 };
	obj_buf_reserve(&out, (size_t)(file_pos + sym_buf.len + strtab.len));

	if (is_bigobj) {
		static const uint8_t bigobj_clsid[16] = {
			0xc7, 0xa1, 0xba, 0xd1, 0xee, 0xba, 0xa9, 0x4b,
			0xaf, 0x20, 0xfa, 0xf6, 0x6a, 0xa4, 0xdc, 0xb8
		};
		obj_buf_put_u16(&out, 0u);
		obj_buf_put_u16(&out, 0xffffu);
		obj_buf_put_u16(&out, 2u);
		obj_buf_put_u16(&out, machine);
		obj_buf_put_u32(&out, 0u);
		obj_buf_put(&out, bigobj_clsid, 16);
		obj_buf_put_u32(&out, 0u);
		obj_buf_put_u32(&out, 0u);
		obj_buf_put_u32(&out, 0u);
		obj_buf_put_u32(&out, 0u);
		obj_buf_put_u32(&out, n_active);
		obj_buf_put_u32(&out, ptr_sym);
		obj_buf_put_u32(&out, n_coff_syms);
	} else {
		obj_buf_put_u16(&out, machine);
		obj_buf_put_u16(&out, (uint16_t)n_active);
		obj_buf_put_u32(&out, 0u);
		obj_buf_put_u32(&out, ptr_sym);
		obj_buf_put_u32(&out, n_coff_syms);
		obj_buf_put_u16(&out, 0u);
		obj_buf_put_u16(&out, 0u);
	}

	for (size_t i = 0; i < nsecs; i++) {
		const ObjSec *s = &secs[i];
		uint32_t alg = obj_log2_align(s->align, 13u);
		uint32_t ch = (uint32_t)s->flags | ((alg + 1u) << 20);
		uint64_t ssz = ((int)i == addrsig_sec_idx) ? (uint64_t)addrsig.len : s->size;
		uint16_t nrel_hdr = (uint16_t)s->nrelocs;
		if (s->nrelocs >= 0xffffu) {
			ch |= IMAGE_SCN_LNK_NRELOC_OVFL;
			nrel_hdr = 0xffffu;
		}
		obj_buf_put(&out, sec_names[i], 8);
		obj_buf_put_u32(&out, 0u);
		obj_buf_put_u32(&out, 0u);
		obj_buf_put_u32(&out, (uint32_t)ssz);
		obj_buf_put_u32(&out, (uint32_t)lay[i].fileoff);
		obj_buf_put_u32(&out, (uint32_t)lay[i].reloff);
		obj_buf_put_u32(&out, 0u);
		obj_buf_put_u16(&out, nrel_hdr);
		obj_buf_put_u16(&out, 0u);
		obj_buf_put_u32(&out, ch);
	}

	for (size_t i = 0; i < nsecs; i++) {
		const ObjSec *s = &secs[i];
		const ObjBuf *b = ((int)i == addrsig_sec_idx) ? &addrsig : s->buf;
		if (!s->is_nobits && b && b->len > 0) {
			if (out.len < lay[i].fileoff)
				obj_buf_put_zeros(&out, (size_t)(lay[i].fileoff - out.len));
			obj_buf_put(&out, b->data, b->len);
		}
		if (s->nrelocs > 0) {
			if (out.len < lay[i].reloff)
				obj_buf_put_zeros(&out, (size_t)(lay[i].reloff - out.len));
			if (s->nrelocs >= 0xffffu) {
				obj_buf_put_u32(&out, (uint32_t)(s->nrelocs + 1u));
				obj_buf_put_u32(&out, 0u);
				obj_buf_put_u16(&out, 0u);
			}
			for (size_t r = 0; r < s->nrelocs; r++) {
				const ObjReloc *rel = &s->relocs[r];
				uint32_t snum = rel->is_extern
					? sym_to_coff[rel->sym_idx]
					: lay[rel->sym_idx].sec_sym_out;
				obj_buf_put_u32(&out, (uint32_t)rel->offset);
				obj_buf_put_u32(&out, snum);
				obj_buf_put_u16(&out, (uint16_t)rel->type);
			}
		}
	}

	if (out.len < ptr_sym)
		obj_buf_put_zeros(&out, (size_t)(ptr_sym - out.len));
	obj_buf_put(&out, sym_buf.data, sym_buf.len);
	obj_buf_put(&out, strtab.data, strtab.len);

	if (fwrite(out.data, 1, out.len, outf) != out.len)
		die("coff: failed to write object file");

	free(out.data);
	free(addrsig.data);
	free(sym_buf.data);
	free(strtab.data);
	free(sym_to_coff);
	free(sec_names);
	free(lay);
}
