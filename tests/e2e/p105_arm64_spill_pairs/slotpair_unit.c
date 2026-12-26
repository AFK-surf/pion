#include "arm64/all.h"

Target T;
char debug['Z'+1];

static int fails;
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); fails++; } } while (0)

static Ins ld(int cls, int r, int s) { return (Ins){.op = Oload, .cls = cls, .to = TMP(r), .arg = {SLOT(s), R}}; }
static Ins lduw(int cls, int r, int s) { return (Ins){.op = Oloaduw, .cls = cls, .to = TMP(r), .arg = {SLOT(s), R}}; }
static Ins cpld(int cls, int r, int s) { return (Ins){.op = Ocopy, .cls = cls, .to = TMP(r), .arg = {SLOT(s), R}}; }
static Ins st(int cls, int r, int s) {
	int op = cls == Kl ? Ostorel : cls == Kw ? Ostorew : cls == Kd ? Ostored : Ostores;
	return (Ins){.op = op, .cls = Kw, .to = R, .arg = {TMP(r), SLOT(s)}};
}
static Ins stz(int cls, int s) {
	int op = cls == Kl ? Ostorel : cls == Kw ? Ostorew : cls == Kd ? Ostored : Ostores;
	return (Ins){.op = op, .cls = Kw, .to = R, .arg = {CON_Z, SLOT(s)}};
}
static Ins cpst(int cls, int r, int s) { return (Ins){.op = Ocopy, .cls = cls, .to = SLOT(s), .arg = {TMP(r), R}}; }
static Ins cpstz(int cls, int s) { return (Ins){.op = Ocopy, .cls = cls, .to = SLOT(s), .arg = {CON_Z, R}}; }

static int pr(Ins a, Ins b, uint pad, ArmSlotPair *p) { Ins v[2] = {a, b}; return arm64_slotpair(v, pad, p); }

int
main(void)
{
	ArmSlotPair p;
	/* 64-bit reload pair, descending program order: low slot is Rt */
	CHECK(pr(ld(Kl, R1, 6), ld(Kl, R0, 4), 0, &p));
	CHECK(p.load == 1 && p.cls == Kl && p.lo == R0 && p.hi == R1 && p.offset == 16 + 16);
	CHECK(rsval(p.slot) == 4);
	/* ascending order, copy-form reload, padding counted */
	CHECK(pr(cpld(Kl, R2, 4), ld(Kl, R3, 6), 8, &p));
	CHECK(p.lo == R2 && p.hi == R3 && p.offset == 16 + 8 + 16);
	/* 32-bit spill stores (store + copy-to-slot) on adjacent 4-byte slots */
	CHECK(pr(st(Kw, R5, 9), cpst(Kw, R4, 8), 0, &p));
	CHECK(p.load == 0 && p.cls == Kw && p.lo == R4 && p.hi == R5 && p.offset == 16 + 32);
	/* stores may use the same source register twice */
	CHECK(pr(st(Kl, R7, 4), st(Kl, R7, 6), 0, &p) && p.lo == R7 && p.hi == R7);
	/* s >= 0 local alloc slots are paired (no firstspill restriction) */
	CHECK(pr(ld(Kl, R1, 0), ld(Kl, R2, 2), 0, &p));
	CHECK(p.load == 1 && p.cls == Kl && p.lo == R1 && p.hi == R2 && p.offset == 16);
	CHECK(pr(st(Kl, R1, 2), st(Kl, R2, 4), 0, &p));
	CHECK(p.load == 0 && p.cls == Kl && p.lo == R1 && p.hi == R2 && p.offset == 24);
	CHECK(pr(st(Kw, R1, 0), st(Kw, R2, 1), 0, &p));
	CHECK(p.load == 0 && p.cls == Kw && p.lo == R1 && p.hi == R2 && p.offset == 16);
	/* Oloaduw (Kw and Kl) pairs as Kw 4-byte zero-extending ldp wLo, wHi */
	CHECK(pr(lduw(Kl, R1, 4), lduw(Kl, R2, 5), 0, &p));
	CHECK(p.load == 1 && p.cls == Kw && p.lo == R1 && p.hi == R2 && p.offset == 32);
	CHECK(pr(lduw(Kw, R3, 5), ld(Kw, R4, 4), 0, &p));
	CHECK(p.load == 1 && p.cls == Kw && p.lo == R4 && p.hi == R3 && p.offset == 32);
	CHECK(pr(lduw(Kl, R1, 4), cpld(Kw, R2, 5), 0, &p));
	CHECK(p.load == 1 && p.cls == Kw && p.lo == R1 && p.hi == R2 && p.offset == 32);
	/* FP Kd/Ks loads and stores */
	CHECK(pr(ld(Kd, V1, 4), ld(Kd, V2, 6), 0, &p));
	CHECK(p.load == 1 && p.cls == Kd && p.lo == V1 && p.hi == V2 && p.offset == 32);
	CHECK(pr(cpld(Ks, V30, 5), ld(Ks, V0, 4), 0, &p));
	CHECK(p.load == 1 && p.cls == Ks && p.lo == V0 && p.hi == V30 && p.offset == 32);
	CHECK(pr(st(Kd, V3, 6), cpst(Kd, V2, 4), 0, &p));
	CHECK(p.load == 0 && p.cls == Kd && p.lo == V2 && p.hi == V3 && p.offset == 32);
	CHECK(pr(st(Ks, V4, 0), st(Ks, V4, 1), 0, &p));
	CHECK(p.load == 0 && p.cls == Ks && p.lo == V4 && p.hi == V4 && p.offset == 16);
	/* CON_Z integer stores (dual zero and mixed zero, Kw/Kl, store/copy) */
	CHECK(pr(stz(Kl, 4), stz(Kl, 6), 0, &p));
	CHECK(p.load == 0 && p.cls == Kl && p.lo == -1 && p.hi == -1 && p.offset == 32);
	CHECK(pr(st(Kl, R1, 6), stz(Kl, 4), 0, &p));
	CHECK(p.load == 0 && p.cls == Kl && p.lo == -1 && p.hi == R1 && p.offset == 32);
	CHECK(pr(cpst(Kl, R2, 4), cpstz(Kl, 6), 0, &p));
	CHECK(p.load == 0 && p.cls == Kl && p.lo == R2 && p.hi == -1 && p.offset == 32);
	CHECK(pr(stz(Kw, 5), cpst(Kw, R3, 4), 0, &p));
	CHECK(p.load == 0 && p.cls == Kw && p.lo == R3 && p.hi == -1 && p.offset == 32);
	/* ldp with Rt == Rt2 is UNPREDICTABLE: rejected */
	CHECK(!pr(ld(Kl, R1, 4), ld(Kl, R1, 6), 0, &p));
	CHECK(!pr(ld(Kw, R1, 4), cpld(Kw, R1, 5), 0, &p));
	CHECK(!pr(ld(Kd, V1, 4), ld(Kd, V1, 6), 0, &p));
	CHECK(!pr(lduw(Kl, R1, 4), lduw(Kl, R1, 5), 0, &p));
	/* incoming stack arguments (negative slots) */
	CHECK(!pr(ld(Kl, R1, -2), ld(Kl, R2, -4), 0, &p));
	CHECK(!pr(st(Kl, R1, -2), st(Kl, R2, 0), 0, &p));
	/* mixed load/store, mixed width, mixed int/fp */
	CHECK(!pr(ld(Kl, R1, 4), st(Kl, R2, 6), 0, &p));
	CHECK(!pr(ld(Kl, R1, 4), ld(Kw, R2, 6), 0, &p));
	CHECK(!pr(ld(Kl, R1, 4), ld(Kd, V2, 6), 0, &p));
	CHECK(!pr(ld(Kd, V1, 4), ld(Ks, V2, 6), 0, &p));
	CHECK(!pr(lduw(Kl, R1, 4), ld(Kl, R2, 6), 0, &p));
	/* not adjacent / overlapping */
	CHECK(!pr(ld(Kl, R1, 4), ld(Kl, R2, 8), 0, &p));
	CHECK(!pr(ld(Kl, R1, 4), ld(Kl, R2, 4), 0, &p));
	CHECK(!pr(ld(Kw, R1, 4), ld(Kw, R2, 6), 0, &p));
	/* misaligned 8-byte pair: offset 16 + 4*5 = 36 */
	CHECK(!pr(ld(Kl, R1, 5), ld(Kl, R2, 7), 0, &p));
	CHECK(!pr(ld(Kd, V1, 5), ld(Kd, V2, 7), 0, &p));
	/* imm7 range: offset/w <= 63 only */
	CHECK(pr(ld(Kl, R1, 122), ld(Kl, R2, 124), 0, &p) && p.offset == 504);
	CHECK(!pr(ld(Kl, R1, 124), ld(Kl, R2, 126), 0, &p));
	CHECK(pr(ld(Kd, V1, 122), ld(Kd, V2, 124), 0, &p) && p.offset == 504);
	CHECK(!pr(ld(Kd, V1, 124), ld(Kd, V2, 126), 0, &p));
	CHECK(pr(ld(Kw, R1, 59), ld(Kw, R2, 60), 0, &p) && p.offset == 252);
	CHECK(!pr(ld(Kw, R1, 60), ld(Kw, R2, 61), 0, &p));
	CHECK(pr(ld(Ks, V1, 59), ld(Ks, V2, 60), 0, &p) && p.offset == 252);
	CHECK(!pr(ld(Ks, V1, 60), ld(Ks, V2, 61), 0, &p));
	CHECK(!pr(ld(Kl, R1, 4), ld(Kl, R2, 6), 0xfffffff0u, &p));
	/* fp, lr, sp, virtual temps */
	CHECK(!pr(ld(Kl, FP, 4), ld(Kl, R2, 6), 0, &p));
	CHECK(!pr(st(Kl, LR, 4), st(Kl, R2, 6), 0, &p));
	CHECK(!pr(st(Kl, SP, 4), st(Kl, R2, 6), 0, &p));
	CHECK(!pr(ld(Kl, Tmp0, 4), ld(Kl, R2, 6), 0, &p));
	/* non-zero RCon, UNDEF, CON_Z load, FP CON_Z store: all rejected */
	{
		Ins v[2] = {st(Kl, R1, 4), st(Kl, R2, 6)};
		v[0].arg[0] = CON(2);
		CHECK(!arm64_slotpair(v, 0, &p));
		v[0].arg[0] = UNDEF;
		CHECK(!arm64_slotpair(v, 0, &p));
	}
	{
		Ins v[2] = {ld(Kl, R1, 4), ld(Kl, R2, 6)};
		v[0].to = CON_Z;
		CHECK(!arm64_slotpair(v, 0, &p));
	}
	CHECK(!pr(stz(Kd, 4), st(Kd, V2, 6), 0, &p));
	CHECK(!pr(stz(Ks, 4), st(Ks, V2, 5), 0, &p));
	CHECK(!pr(cpstz(Kd, 4), cpst(Kd, V2, 6), 0, &p));
	CHECK(!pr(cpstz(Ks, 4), cpst(Ks, V2, 5), 0, &p));
	/* Ocopy RSlot -> RSlot: rejected */
	{
		Ins v[2] = {
			{.op = Ocopy, .cls = Kl, .to = SLOT(4), .arg = {SLOT(8), R}},
			{.op = Ocopy, .cls = Kl, .to = SLOT(6), .arg = {SLOT(10), R}},
		};
		CHECK(!arm64_slotpair(v, 0, &p));
	}
	/* another op in the window */
	{
		Ins v[2] = {ld(Kl, R1, 4), {.op = Oadd, .cls = Kl, .to = TMP(R2), .arg = {TMP(R1), TMP(R1)}}};
		CHECK(!arm64_slotpair(v, 0, &p));
	}
	printf(fails ? "slotpair unit: %d FAIL\n" : "slotpair unit: OK%.0d\n", fails);
	return fails != 0;
}
