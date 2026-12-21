#include "arm64/all.h"
#include <string.h>

/* K1(a) negative-control harness (tests/qbe_contract/run.sh).
 * Builds a minimal post-rega Fn and runs qbe_check_fn() directly on it so we
 * verify that vendor/qbe/check.c rejects cross-target ops, invalid Ocall
 * operand kinds, and Oswap writing globally live registers. */

Target T;
char debug['Z'+1];

extern Target T_amd64_sysv;
extern Target T_arm64;
extern Target T_arm64_apple, T_arm64_win;
extern Target T_rv64;

static int
slot_copies(char *target, char *path)
{
	char *names[] = {"slot_w", "slot_l", "slot_far", "slot_fp", "slot_high"};
	int classes[] = {Kw, Kl, Kl, Kd, Kw};
	Con cons[4] = {[2] = {.type = CBits}, [3] = {.type = CBits, .bits.i = 1LL << 32}};
	int obj = !strcmp(path + strlen(path) - 2, ".o");
	FILE *out = fopen(path, "wb");
	if (!out)
		return 1;
	T = !strcmp(target, "arm64_apple") ? T_arm64_apple : !strcmp(target, "arm64_win") ? T_arm64_win : T_arm64;
	if (obj) {
		if (T.apple) arm64_macho_begin(0, 0);
		else if (T.windows) arm64_coff_begin();
		else arm64_elf_begin();
	}
	for (int idx = 0; idx < 5; idx++) {
		int cls = classes[idx], slot = idx == 2 ? 9000 : 0;
		Ins ins[] = {
			{KWIDE(cls) ? Ostorel : Ostorew, Kw, R, {TMP(R0), SLOT(slot)}},
			{Ocopy, cls, SLOT(slot), {CON(idx == 4 ? 3 : 2), R}},
			{Oload, KWIDE(cls) ? Kl : Kw, TMP(R0), {SLOT(slot), R}},
		};
		Blk blk = {.name = "start", .ins = ins, .nins = 3, .jmp = {Jret0, CALL(1)}};
		Blk *entry = &blk;
		Fn fn = {.name = names[idx], .lnk.export = 1, .start = entry, .rpo = &entry,
			.nblk = 1, .slot = slot + 4, .con = cons, .ncon = 4, .reg = BIT(R0)};
		if (!obj) T.emitfn(&fn, out);
		else if (T.apple) arm64_macho_fn(&fn);
		else if (T.windows) arm64_coff_fn(&fn);
		else arm64_elf_fn(&fn);
	}
	if (obj) {
		if (T.apple) arm64_macho_finish(out);
		else if (T.windows) arm64_coff_finish(out);
		else arm64_elf_finish(out);
	}
	return fclose(out) != 0;
}

static int
run_one(Target *tgt, Ins ins)
{
	Fn fn;
	Blk blk;
	Tmp tmps[Tmp0];
	Addr mems[1];
	Con cons[1];

	memset(&fn, 0, sizeof fn);
	memset(&blk, 0, sizeof blk);
	memset(tmps, 0, sizeof tmps);
	memset(mems, 0, sizeof mems);
	memset(cons, 0, sizeof cons);

	T = *tgt;
	qbe_check = 1;
	qbe_check_init();

	fn.name = "k1a_neg";
	fn.start = &blk;
	fn.tmp = tmps;
	fn.ntmp = Tmp0;
	fn.mem = mems;
	fn.nmem = 1;
	fn.con = cons;
	fn.ncon = 1;
	mems[0].base = TMP(tgt->gpr0);
	mems[0].index = R;

	blk.name = "start";
	blk.ins = &ins;
	blk.nins = 1;
	blk.jmp.type = Jret0;
	blk.jmp.arg = R;

	qbe_check_fn(&fn);
	return 0;
}

int
main(int argc, char **argv)
{
	const char *c;
	int r0, r1, rbp, rsp, x18, sp;

	if (argc == 4 && !strcmp(argv[1], "slots"))
		return slot_copies(argv[2], argv[3]);
	if (argc != 2) {
		fprintf(stderr, "usage: check_neg <case>\n");
		return 2;
	}
	c = argv[1];

	/* amd64 physical register indices relative to T_amd64_sysv.gpr0 / fpr0 */
	r0  = T_amd64_sysv.gpr0 + 0;  /* RAX */
	r1  = T_amd64_sysv.gpr0 + 1;  /* RCX */
	rbp = T_amd64_sysv.gpr0 + 14; /* RBP */
	rsp = T_amd64_sysv.gpr0 + 15; /* RSP */
	int xmm0 = T_amd64_sysv.fpr0 + 0;
	int xmm1 = T_amd64_sysv.fpr0 + 1;

	/* arm64 physical register indices relative to T_arm64.gpr0 (R0) */
	x18 = T_arm64.gpr0 + 18;      /* R18 (platform reserved) */
	sp  = T_arm64.gpr0 + 31;      /* SP */

	if (strcmp(c, "sign_bit") == 0) {
		Con con = {.type = CBits};
		Fn fn = {.con = &con};
		Ins ins[] = {{Oacmp, Kl, R, {TMP(SP), CON(0)}}, {.op = Odbgloc}, {.op = Onop}};
		Blk b = {.ins = ins, .nins = 3, .jmp.type = Jjfislt};
		uint bit;
		if (arm64_tbz_ins(&b, &fn, &bit))
			return 1;
		ins[0].arg[0] = TMP(R0);
		con.bits.i = (int64_t)1 << 32;
		if (arm64_tbz_ins(&b, &fn, &bit))
			return 1;
		ins[0].cls = Kw;
		if (arm64_tbz_ins(&b, &fn, &bit) != ins || bit != 31)
			return 1;
		con.bits.i++;
		if (arm64_tbz_ins(&b, &fn, &bit))
			return 1;
		con = (Con){.type = CAddr};
		ins[0].cls = Kl;
		if (arm64_tbz_ins(&b, &fn, &bit) || arm64_is_zcon(&fn, CON(0)))
			return 1;
		con.type = CBits;
		ins[0] = (Ins){Oafcmp, Kd, R, {TMP(V0), CON(0)}};
		return arm64_tbz_ins(&b, &fn, &bit) != 0;
	}
	if (strcmp(c, "pos_swap") == 0)
		return run_one(&T_amd64_sysv, (Ins){Oswap, Kl, R, {TMP(r0), TMP(r1)}});
	if (strcmp(c, "pos_amd64_div_kd") == 0)
		return run_one(&T_amd64_sysv, (Ins){Odiv, Kd, TMP(xmm0), {TMP(xmm0), TMP(xmm1)}});
	if (strcmp(c, "pos_arm64_div_kl") == 0)
		return run_one(&T_arm64, (Ins){Odiv, Kl, TMP(T_arm64.gpr0), {TMP(T_arm64.gpr0), TMP(T_arm64.gpr0 + 1)}});
	if (strcmp(c, "neg_amd64_div_kl") == 0)
		return run_one(&T_amd64_sysv, (Ins){Odiv, Kl, TMP(r0), {TMP(r0), TMP(r1)}});
	if (strcmp(c, "neg_amd64_stoui") == 0)
		return run_one(&T_amd64_sysv, (Ins){Ostoui, Kw, TMP(r0), {TMP(xmm0), R}});
	if (strcmp(c, "neg_cross_op_amd64") == 0)
		return run_one(&T_amd64_sysv, (Ins){Oacmp, Kl, R, {TMP(r0), TMP(r1)}});
	if (strcmp(c, "neg_cross_op_arm64") == 0)
		return run_one(&T_arm64, (Ins){Oxcmp, Kl, R, {TMP(T_arm64.gpr0), TMP(T_arm64.gpr0 + 1)}});
	if (strcmp(c, "neg_cross_op_rv64") == 0)
		return run_one(&T_rv64, (Ins){Oacmp, Kl, R, {TMP(T_rv64.gpr0), TMP(T_rv64.gpr0 + 1)}});
	if (strcmp(c, "neg_call_slot") == 0)
		return run_one(&T_amd64_sysv, (Ins){Ocall, Kw, R, {SLOT(0), CALL(0)}});
	if (strcmp(c, "neg_call_mem") == 0)
		return run_one(&T_amd64_sysv, (Ins){Ocall, Kw, R, {MEM(0), CALL(0)}});
	if (strcmp(c, "neg_swap_rsp") == 0)
		return run_one(&T_amd64_sysv, (Ins){Oswap, Kl, R, {TMP(r0), TMP(rsp)}});
	if (strcmp(c, "neg_swap_rbp") == 0)
		return run_one(&T_amd64_sysv, (Ins){Oswap, Kl, R, {TMP(rbp), TMP(r0)}});
	if (strcmp(c, "neg_swap_slot") == 0)
		return run_one(&T_amd64_sysv, (Ins){Oswap, Kl, R, {TMP(r0), SLOT(0)}});
	if (strcmp(c, "neg_swap_arm64_sp") == 0)
		return run_one(&T_arm64, (Ins){Oswap, Kl, R, {TMP(T_arm64.gpr0), TMP(sp)}});
	if (strcmp(c, "neg_swap_arm64_x18") == 0)
		return run_one(&T_arm64, (Ins){Oswap, Kl, R, {TMP(T_arm64.gpr0), TMP(x18)}});

	fprintf(stderr, "unknown case: %s\n", c);
	return 2;
}
