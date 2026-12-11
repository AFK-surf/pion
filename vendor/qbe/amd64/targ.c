#include "all.h"

Amd64Op amd64_op[NOp] = {
#define O(op, t, x) [O##op] =
#define X(nm, zf, lf) { nm, zf, lf, },
	#include "../ops.h"
};

static int
amd64_memargs(int op)
{
	return amd64_op[op].nmem;
}

#define AMD64_COMMON \
	.gpr0 = RAX, \
	.ngpr = NGPR, \
	.fpr0 = XMM0, \
	.nfpr = NFPR, \
	.rglob = BIT(RBP) | BIT(RSP), \
	.nrglob = 2, \
	.memargs = amd64_memargs, \
	.abi0 = elimsb, \
	.isel = amd64_isel, \
	.cansel = 1, \
	.jtblclob = BIT(R10) | BIT(R11), \
	.jtblidx = R10, \
	.njtblclob = 2,

Target T_amd64_sysv = {
	.name = "amd64_sysv",
	.emitfin = elf_emitfin,
	.asloc = ".L",
	.abi1 = amd64_sysv_abi,
	.rsave = amd64_sysv_rsave,
	.nrsave = {NGPS_SYSV, NFPS},
	.retregs = amd64_sysv_retregs,
	.argregs = amd64_sysv_argregs,
	.emitfn = amd64_sysv_emitfn,
	AMD64_COMMON
};

Target T_amd64_apple = {
	.name = "amd64_apple",
	.apple = 1,
	.emitfin = macho_emitfin,
	.asloc = "L",
	.assym = "_",
	.abi1 = amd64_sysv_abi,
	.rsave = amd64_sysv_rsave,
	.nrsave = {NGPS_SYSV, NFPS},
	.retregs = amd64_sysv_retregs,
	.argregs = amd64_sysv_argregs,
	.emitfn = amd64_sysv_emitfn,
	AMD64_COMMON
};

Target T_amd64_win = {
	.name = "amd64_win",
	.windows = 1,
	.emitfin = pe_emitfin,
	.asloc = "L",
	.abi1 = amd64_winabi_abi,
	.rsave = amd64_winabi_rsave,
	.nrsave = {NGPS_WIN, NFPS_WIN},
	.retregs = amd64_winabi_retregs,
	.argregs = amd64_winabi_argregs,
	.emitfn = amd64_winabi_emitfn,
	AMD64_COMMON
};

/* K1 (-K, check.c): the System V AMD64 and Microsoft x64 register
 * conventions, written from the ABI documents and not from the tables
 * above, which qbe_check_abitab() holds against them. */
static char *
amd64_check_rname(int r)
{
	static char *gp[] = {"rax", "rcx", "rdx", "rsi", "rdi", "r8", "r9", "r10",
		"r11", "rbx", "r12", "r13", "r14", "r15", "rbp", "rsp"};
	static char buf[8];

	if (r >= RAX && r <= RSP)
		return gp[r - RAX];
	if (r >= XMM0 && r <= XMM15) {
		snprintf(buf, sizeof buf, "xmm%d", r - XMM0);
		return buf;
	}
	return "?";
}

void
amd64_check_abi(void)
{
	qbe_check_sp = RSP;
	static int sysv_vol[] = {
		RAX, RCX, RDX, RSI, RDI, R8, R9, R10, R11,
		XMM0, XMM1, XMM2, XMM3, XMM4, XMM5, XMM6, XMM7,
		XMM8, XMM9, XMM10, XMM11, XMM12, XMM13, XMM14, XMM15, -1
	};
	static int sysv_nonvol[] = {RBX, RBP, RSP, R12, R13, R14, R15, -1};
	static int win_vol[] = {
		RAX, RCX, RDX, R8, R9, R10, R11,
		XMM0, XMM1, XMM2, XMM3, XMM4, XMM5, -1
	};
	static int win_nonvol[] = {
		RBX, RBP, RDI, RSI, RSP, R12, R13, R14, R15,
		XMM6, XMM7, XMM8, XMM9, XMM10, XMM11, XMM12, XMM13,
		XMM14, XMM15, -1
	};
	/* written by the emitters behind the allocator's back */
	static int scratch[] = {R10, R11, XMM15, -1};
	int *sysv_saved[] = {amd64_sysv_rclob, 0};
	int *win_saved[] = {amd64_winabi_rclob, amd64_winabi_xclob, 0};

	if (!(T.rglob & BIT(RSP)) || !(T.rglob & BIT(RBP)))
		qbe_check_abifail("%rsp / %rbp not reserved", RSP);
	if (T.windows)
		qbe_check_abitab(win_vol, win_nonvol, win_saved, scratch, amd64_check_rname);
	else
		qbe_check_abitab(sysv_vol, sysv_nonvol, sysv_saved, scratch, amd64_check_rname);
}
