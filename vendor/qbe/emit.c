#include "all.h"

enum {
	SecText,
	SecData,
	SecBss,
};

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
		if (!T.apple && !T.windows && is_pion_internal_sym(n))
			fprintf(f, ".hidden %s%s\n", pfx, n);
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
		if (d->lnk->common) {
			if (zero == -1)
				die("invalid common data definition");
			pe_addrsig_sym(d->name);
			p = d->name[0] == '"' ? "" : T.assym;
			fprintf(f, ".comm %s%s,%"PRId64,
				p, d->name, zero);
			if (d->lnk->align)
				fprintf(f, ",%d", d->lnk->align);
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
