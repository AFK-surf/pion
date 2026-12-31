#!/bin/sh
# P161: `weak` read-only data (content-named string literals shared by several
# objects, `compiler/src/core/qbe.pion` `qbe_use_weak_str_lits`).
# 1. parse: weak data only in the default or a flagless `.rodata` section, never
#    combined with export/thread/common or a quoted name;
# 2. every target's text (7, plus `--seh` on Windows) and object (5) form
#    carries the weak, hidden / private-extern / COMDAT-any linkage of the
#    definition, and object relocations (code `+24`, static pointer tables) name the symbol itself;
# 3. on the host, two objects defining the same weak literal link (text and
#    --obj, with --gc-sections / -dead_strip) without a linker message into one
#    copy that every code and data reference from both objects resolves to, and
#    the jump table of neither goes with the copy that is dropped. A Mac with
#    Rosetta does the same for `amd64_apple`.
# 4. shared string literals (`pion_str_h<32 hex>_hdr`) in object form: ELF pools
#    them in SHF_MERGE sections, Mach-O names them linker-private, COFF gives the
#    COMDAT a short name. Linked, equal contents share one address, contents that
#    differ (in length only too) never do, no literal is named in the image, and
#    `ld -r`, a linker that does not merge and objects that still name their
#    literals (assembler text) all give a correct program. A writable object
#    with a literal's name stays writable, and a function whose name only starts
#    like one keeps it.
set -eu

QBE="${PION_QBE:-${1:-}}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
[ -n "$QBE" ] || QBE="$ROOT_DIR/out/qbe"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# 1. Parser contract.
bad=0
for lnk in 'weak section ".data"' 'weak section ".rodata" "a"' 'weak export' 'weak thread' 'weak common'; do
  printf '%s data $x = { b 1 }\n' "$lnk" > "$TMP_DIR/bad.ssa"
  if "$QBE" -o /dev/null "$TMP_DIR/bad.ssa" 2>/dev/null; then
    echo "FAIL: QBE accepted '$lnk data'" >&2
    bad=1
  fi
done
printf 'weak data $"q" = { b 1 }\n' > "$TMP_DIR/bad.ssa"
if "$QBE" -o /dev/null "$TMP_DIR/bad.ssa" 2>/dev/null; then
  echo "FAIL: QBE accepted a quoted weak data name" >&2
  bad=1
fi
[ "$bad" -eq 0 ] || exit 1
for ok in 'weak section ".rodata"' 'weak' 'section ".rodata" weak'; do
  printf '%s data $x = { b 1 }\n' "$ok" > "$TMP_DIR/ok.ssa"
  "$QBE" -o /dev/null "$TMP_DIR/ok.ssa"
done
echo "p161 weak data parse (6 negative, 3 positive): OK"

# One unit per side: the shared weak literal (a Pion string header, whose
# `+24` is the `PionString` object: `len` then the bytes) and cstring, a `+24` code
# reference, a direct code reference, a static pointer table and a jump table.
for side in a b; do
  [ "$side" = a ] && n=10 || n=20
  cat > "$TMP_DIR/u_$side.ssa" <<SSA
weak section ".rodata" data \$wk_lit = align 8 { w 0, w 0, w 1, h 1, h 3, l 0, l 23, b "weak-rodata-marker-7f3a", b 0 }
weak section ".rodata" data \$wk_cs = { b "cstr-marker-91c2", b 0 }
export data \$wk_tab_$side = align 8 { l \$wk_lit + 24, l \$wk_cs }
export function l \$wk_get_$side() {
@start
	%p =l add \$wk_lit, 24
	ret %p
}
export function l \$wk_cs_$side() {
@start
	%p =l copy \$wk_cs
	ret %p
}
export function w \$wk_jt_$side(w %k) {
@start
	jtbl %k, @other, @k0, @k1, @k2, @k3
@k0
	ret $n
@k1
	ret $((n + 1))
@k2
	ret $((n + 2))
@k3
	ret $((n + 3))
@other
	ret $((n + 4))
}
SSA
done

# 2. Every target: text and object linkage.
for t in amd64_sysv amd64_apple amd64_win arm64 arm64_apple arm64_win rv64; do
  "$QBE" -t "$t" -o "$TMP_DIR/u_a_$t.s" "$TMP_DIR/u_a.ssa"
done
for t in amd64_win arm64_win; do
  "$QBE" -t "$t" --seh -o "$TMP_DIR/u_a_${t}_seh.s" "$TMP_DIR/u_a.ssa"
done
for t in amd64_sysv amd64_win arm64 arm64_apple arm64_win; do
  "$QBE" -t "$t" --obj -o "$TMP_DIR/u_a_$t.o" "$TMP_DIR/u_a.ssa"
done
python3 -S - "$TMP_DIR" <<'PY'
import struct, sys
d = sys.argv[1]
def s(t): return open(f"{d}/u_a_{t}.s").read()
fails = []
def need(cond, msg):
    if not cond: fails.append(msg)
for t in ("amd64_sysv", "arm64", "rv64"):
    a = s(t)
    for sym in ("wk_lit", "wk_cs"):
        need(f".section .rodata.{sym}," in a and f".weak {sym}\n" in a and f".hidden {sym}\n" in a, f"{t} .s {sym}")
for t in ("amd64_apple", "arm64_apple"):
    a = s(t)
    for sym in ("_wk_lit", "_wk_cs"):
        need(f".weak_definition {sym}\n" in a and f".private_extern {sym}\n" in a, f"{t} .s {sym}")
    need(a.count(".section __TEXT,__const") >= 2, f"{t} .s __TEXT,__const")
for t in ("amd64_win", "arm64_win"):
    a, seh = s(t), s(t + "_seh")
    for sym in ("wk_lit", "wk_cs"):
        # MinGW / GNU as: `.rdata$<sym>` + `.linkonce discard`.
        need(f'.section .rdata${sym},"dr"\n.linkonce discard\n' in a, f"{t} .s {sym} .linkonce discard")
        # `--seh` (MSVC / Clang): 4-operand COMDAT `discard,<sym>`.
        need(f'.section .rdata,"dr",discard,{sym}\n' in seh, f"{t} --seh .s {sym} COMDAT discard")
        need(f"one_only,{sym}\n" not in seh and f'.rdata${sym},"dr"\n.linkonce one_only' not in a, f"{t} .s {sym} not one_only")

def elf(t):
    b = open(f"{d}/u_a_{t}.o", "rb").read()
    shoff, = struct.unpack_from("<Q", b, 0x28)
    shnum, shstrndx = struct.unpack_from("<HH", b, 0x3c)
    secs = [struct.unpack_from("<IIQQQQIIQQ", b, shoff + i * 64) for i in range(shnum)]
    def name(off, tab): return b[tab + off:b.index(b"\0", tab + off)].decode()
    shstr = secs[shstrndx][4]
    names = [name(sc[0], shstr) for sc in secs]
    symtab = next(i for i, sc in enumerate(secs) if sc[1] == 2)
    strtab = secs[secs[symtab][6]][4]
    syms = []
    for k in range(secs[symtab][5] // 24):
        nm, info, other, shndx, _, _ = struct.unpack_from("<IBBHQQ", b, secs[symtab][4] + k * 24)
        syms.append((name(nm, strtab), info >> 4, other & 3, shndx))
    for sym in ("wk_lit", "wk_cs"):
        e = [x for x in syms if x[0] == sym]
        need(len(e) == 1 and e[0][1] == 2 and e[0][2] == 2 and names[e[0][3]] == f".rodata.{sym}",
             f"{t} .o {sym} STB_WEAK STV_HIDDEN in .rodata.{sym}: {e}")
    refs = set()
    for sc in secs:
        if sc[1] != 4:
            continue
        for k in range(sc[5] // 24):
            _, info, _ = struct.unpack_from("<QQq", b, sc[4] + k * 24)
            refs.add(syms[info >> 32][0])
    need({"wk_lit", "wk_cs"} <= refs, f"{t} .o relocations name the weak symbols: {sorted(refs)}")

def coff(t):
    b = open(f"{d}/u_a_{t}.o", "rb").read()
    _, nsec, _, symptr, nsym, opt, _ = struct.unpack_from("<HHIIIHH", b, 0)
    strtab = symptr + nsym * 18
    secs = [b[20 + opt + i * 40:20 + opt + i * 40 + 8] for i in range(nsec)]
    syms, k = [], 0
    while k < nsym:
        raw = b[symptr + k * 18:symptr + k * 18 + 18]
        if raw[:4] == b"\0\0\0\0":
            off, = struct.unpack_from("<I", raw, 4)
            nm = b[strtab + off:b.index(b"\0", strtab + off)].decode()
        else:
            nm = raw[:8].rstrip(b"\0").decode()
        _, sec, _, cls, naux = struct.unpack_from("<IhHBB", raw, 8)
        aux = b[symptr + (k + 1) * 18:symptr + (k + 1) * 18 + 18] if naux else b""
        syms.append((nm, sec, cls, aux))
        k += 1 + naux
    for sym in ("wk_lit", "wk_cs"):
        e = [x for x in syms if x[0] == sym]
        need(len(e) == 1 and e[0][2] == 2, f"{t} .o {sym} external: {e}")
        if not e:
            continue
        secsym = [x for x in syms if x[1] == e[0][1] and x[3]]
        need(len(secsym) == 1 and secsym[0][3][14] == 2 and secs[e[0][1] - 1].startswith(b".rdata"),
             f"{t} .o {sym} in .rdata COMDAT IMAGE_COMDAT_SELECT_ANY: {secsym}")

def macho(t):
    b = open(f"{d}/u_a_{t}.o", "rb").read()
    ncmds, = struct.unpack_from("<I", b, 16)
    off, sects = 32, []
    for _ in range(ncmds):
        cmd, sz = struct.unpack_from("<II", b, off)
        if cmd == 0x19:
            nsect, = struct.unpack_from("<I", b, off + 64)
            for i in range(nsect):
                so = off + 72 + i * 80
                sects.append((b[so:so + 16].rstrip(b"\0").decode(), b[so + 16:so + 32].rstrip(b"\0").decode()))
        if cmd == 0x2:
            symoff, nsyms, stroff, _ = struct.unpack_from("<IIII", b, off + 8)
        off += sz
    seen = set()
    for k in range(nsyms):
        strx, ntype, nsect, ndesc, _ = struct.unpack_from("<IBBHQ", b, symoff + k * 16)
        nm = b[stroff + strx:b.index(b"\0", stroff + strx)].decode()
        if nm in ("_wk_lit", "_wk_cs"):
            need(ntype & 0x11 == 0x11 and ndesc & 0x80 and sects[nsect - 1] == ("__const", "__TEXT"),
                 f"{t} .o {nm} N_EXT|N_PEXT N_WEAK_DEF in __TEXT,__const: type={ntype:#x} desc={ndesc:#x} sect={sects[nsect - 1]}")
            seen.add(nm)
    need(seen == {"_wk_lit", "_wk_cs"}, f"{t} .o weak symbols present: {sorted(seen)}")

for t in ("amd64_sysv", "arm64"): elf(t)
for t in ("amd64_win", "arm64_win"): coff(t)
macho("arm64_apple")
if fails:
    print("FAIL: p161 weak rodata linkage:\n  " + "\n  ".join(fails), file=sys.stderr)
    sys.exit(1)
PY
echo "p161 weak rodata linkage (7-target text + 2 --seh + 5-target --obj): OK"

# 3. Host link: one copy, every reference resolved to it, no linker message.
cat > "$TMP_DIR/drv.c" <<'C'
#include <stdio.h>
#include <string.h>
extern const char *wk_get_a(void), *wk_get_b(void), *wk_cs_a(void), *wk_cs_b(void);
extern const char *wk_tab_a[2], *wk_tab_b[2];
extern int wk_jt_a(int), wk_jt_b(int);
/* The markers reversed, so the driver itself holds no copy of them. */
static int same_rev(const char *s, const char *rev) {
	size_t n = strlen(rev);
	for (size_t i = 0; i < n; i++)
		if (s[i] != rev[n - 1 - i]) return 0;
	return s[n] == 0;
}
int main(void) {
	const char *a = wk_get_a();
	if (a != wk_get_b() || a != wk_tab_a[0] || a != wk_tab_b[0] ||
	    *(const long long *)a != 23 || !same_rev(a + 8, "a3f7-rekram-atador-kaew")) {
		printf("FAIL literal %p %p %p %p\n", (void *)a, (void *)wk_get_b(), (void *)wk_tab_a[0], (void *)wk_tab_b[0]);
		return 1;
	}
	const char *c = wk_cs_a();
	if (c != wk_cs_b() || c != wk_tab_a[1] || c != wk_tab_b[1] || !same_rev(c, "2c19-rekram-rtsc")) {
		printf("FAIL cstring\n");
		return 1;
	}
	for (int k = 0; k < 5; k++)
		if (wk_jt_a(k) != 10 + k || wk_jt_b(k) != 20 + k) {
			printf("FAIL jump table %d: %d %d\n", k, wk_jt_a(k), wk_jt_b(k));
			return 1;
		}
	return 0;
}
C
case "$(uname -s)" in
  Darwin) GC="-Wl,-dead_strip"; OBJ_OK=$([ "$(uname -m)" = arm64 ] && echo 1 || echo 0) ;;
  *) GC="-Wl,--gc-sections"; case "$(uname -m)" in x86_64|amd64|aarch64|arm64) OBJ_OK=1 ;; *) OBJ_OK=0 ;; esac ;;
esac
one_copy() {
  n_lit=$(python3 -S -c 'import sys; print(open(sys.argv[1],"rb").read().count(b"weak-rodata-marker-7f3a"))' "$1")
  n_cs=$(python3 -S -c 'import sys; print(open(sys.argv[1],"rb").read().count(b"cstr-marker-91c2"))' "$1")
  if [ "$n_lit" != 1 ] || [ "$n_cs" != 1 ]; then
    echo "FAIL: p161 $2 kept $n_lit literal / $n_cs cstring copies, want 1 each" >&2
    exit 1
  fi
}
link_run() {
  # $1 label, rest: inputs
  label=$1
  shift
  cc "$@" "$TMP_DIR/drv.c" $GC -o "$TMP_DIR/wk_$label" 2> "$TMP_DIR/ld_$label.txt"
  if [ -s "$TMP_DIR/ld_$label.txt" ]; then
    echo "FAIL: p161 $label link printed:" >&2
    cat "$TMP_DIR/ld_$label.txt" >&2
    exit 1
  fi
  "$TMP_DIR/wk_$label"
  one_copy "$TMP_DIR/wk_$label" "$label"
}
"$QBE" -o "$TMP_DIR/u_a.s" "$TMP_DIR/u_a.ssa"
"$QBE" -o "$TMP_DIR/u_b.s" "$TMP_DIR/u_b.ssa"
link_run asm "$TMP_DIR/u_a.s" "$TMP_DIR/u_b.s"
if [ "$OBJ_OK" = 1 ]; then
  "$QBE" --obj-batch "$TMP_DIR/u_a.ssa" "$TMP_DIR/u_a.o" "$TMP_DIR/u_b.ssa" "$TMP_DIR/u_b.o"
  link_run obj "$TMP_DIR/u_a.o" "$TMP_DIR/u_b.o"
  link_run mixed "$TMP_DIR/u_a.o" "$TMP_DIR/u_b.s"
fi
X64=
if [ "$(uname -s)" = Darwin ] && arch -x86_64 /usr/bin/true 2>/dev/null; then
  "$QBE" -t amd64_apple -o "$TMP_DIR/u_b_amd64_apple.s" "$TMP_DIR/u_b.ssa"
  link_run amd64_apple -arch x86_64 "$TMP_DIR/u_a_amd64_apple.s" "$TMP_DIR/u_b_amd64_apple.s"
  X64=", amd64_apple"
fi
# Weak data that is all zeros (a lazily filled table): one writable copy, which on
# Mach-O is a private common symbol (ld of Xcode 16 rejects two weak zerofills).
for side in a b; do
  cat > "$TMP_DIR/z_$side.ssa" <<SSA
weak data \$wk_zero = align 8 { z 8200 }
export function l \$z_$side() {
@start
	%p =l add \$wk_zero, 8192
	ret %p
}
SSA
  "$QBE" -o "$TMP_DIR/z_$side.s" "$TMP_DIR/z_$side.ssa"
done
for t in amd64_apple arm64_apple; do
  "$QBE" -t "$t" -o "$TMP_DIR/z_$t.s" "$TMP_DIR/z_a.ssa"
  grep -q '^\.private_extern _wk_zero$' "$TMP_DIR/z_$t.s" && grep -q '^\.comm _wk_zero,8200,3$' "$TMP_DIR/z_$t.s" || {
    echo "FAIL: p161 weak zeros: $t .s is not a private common symbol" >&2
    exit 1
  }
done
cat > "$TMP_DIR/z_drv.c" <<'C'
long long *z_a(void), *z_b(void);
int main(void) {
	long long *p = z_a();
	if (p != z_b() || ((unsigned long long)p & 7) || p[0] || p[-1024]) return 1;
	p[0] = 1;
	p[-1024] = 2;
	return z_b()[0] == 1 && z_b()[-1024] == 2 ? 0 : 1;
}
C
zero_link() {
  label=$1
  shift
  cc "$TMP_DIR/z_drv.c" "$@" $GC -o "$TMP_DIR/z_$label" && "$TMP_DIR/z_$label" || {
    echo "FAIL: p161 weak zeros, $label" >&2
    exit 1
  }
}
zero_link asm "$TMP_DIR/z_a.s" "$TMP_DIR/z_b.s"
if [ "$OBJ_OK" = 1 ]; then
  "$QBE" --obj-batch "$TMP_DIR/z_a.ssa" "$TMP_DIR/z_a.o" "$TMP_DIR/z_b.ssa" "$TMP_DIR/z_b.o"
  zero_link obj "$TMP_DIR/z_a.o" "$TMP_DIR/z_b.o"
  zero_link mixed "$TMP_DIR/z_a.o" "$TMP_DIR/z_b.s"
  ar rcs "$TMP_DIR/libz_b.a" "$TMP_DIR/z_b.o"
  zero_link archive "$TMP_DIR/z_a.o" "$TMP_DIR/libz_b.a"
  ld -r -o "$TMP_DIR/z_r.o" "$TMP_DIR/z_a.o" "$TMP_DIR/z_b.o"
  zero_link relocatable "$TMP_DIR/z_r.o"
fi
# 4. Shared string literals. `short` is padded to 40 bytes with and without a
# trailing NUL of its own, `y` fills the largest ELF entry size and `long` is one
# byte over it.
python3 -S - "$TMP_DIR" <<'PY'
import hashlib, sys
d = sys.argv[1]
lits = [b"", b"ab", b"ab\0", b"ab\0\0", b"abc", b"x" * 23, b"x" * 24, b"y" * 95, b"long" * 24]
def key(x): return hashlib.sha256(x).hexdigest()[:32]
def data(x):
    body = "".join(f"b {c}, " for c in x)
    return (f'weak section ".rodata" data $pion_str_h{key(x)}_hdr = align 8 '
            f"{{ w 0, w 0, w 1, h 1, h 3, l 0, l {len(x)}, {body}b 0 }}\n")
for side, order in (("a", range(len(lits))), ("b", reversed(range(len(lits))))):
    out = ""
    for i in order:
        # A literal only this object has shifts the entries of the shared ones.
        out += data(f"{side}{i}".encode()) + data(lits[i])
    refs = ", ".join(f"l $pion_str_h{key(x)}_hdr + 24" for x in lits)
    out += f"export data $tab_{side} = align 8 {{ {refs} }}\n"
    for i, x in enumerate(lits):
        out += (f"export function l $lit_{side}_{i}() {{\n@start\n"
                f"\t%p =l add $pion_str_h{key(x)}_hdr, 24\n\tret %p\n}}\n")
    open(f"{d}/s_{side}.ssa", "w").write(out)
n = len(lits)
c = "#include <stdio.h>\n#include <string.h>\n"
for side in "ab":
    c += f"extern const char *tab_{side}[{n}];\n" + "".join(f"const char *lit_{side}_{i}(void);\n" for i in range(n))
c += "static const int len[] = {" + ", ".join(str(len(x)) for x in lits) + "};\n"
# The contents minus one, so the driver itself holds no copy of them.
c += "static const char *const want[] = {" + ", ".join('"' + "".join(f"\\{b + 1:03o}" for b in x) + '"' for x in lits) + "};\n"
c += "int main(int argc, char **argv) {\n\tint one = argc < 2;\n\t(void)argv;\n"
c += "\tconst char *p[2][" + str(n) + "] = {" + ", ".join("{" + ", ".join(f"lit_{s}_{i}()" for i in range(n)) + "}" for s in "ab") + "};\n"
c += """	for (int s = 0; s < 2; s++)
		for (int i = 0; i < N; i++) {
			const char *q = p[s][i];
			if (q != (s ? tab_b : tab_a)[i] || *(const long long *)q != len[i] || q[8 + len[i]] != 0) goto bad;
			for (int k = 0; k < len[i]; k++)
				if ((char)(q[8 + k] + 1) != want[i][k]) goto bad;
			for (int t = 0; t < 2; t++)
				for (int j = 0; j < N; j++)
					if (i == j ? one && q != p[t][j] : q == p[t][j]) goto bad;
			continue;
		bad:
			printf("FAIL: literal %d of object %d at %p\\n", i, s, (const void *)q);
			return 1;
		}
	return 0;
}
""".replace("N", str(n))
open(f"{d}/s_drv.c", "w").write(c)
PY
for t in amd64_sysv arm64 arm64_apple amd64_win arm64_win; do
  "$QBE" -t "$t" --obj -o "$TMP_DIR/s_a_$t.o" "$TMP_DIR/s_a.ssa"
done
python3 -S - "$TMP_DIR" <<'PY'
import hashlib, struct, sys
d = sys.argv[1]
DIGITS = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz$_"
def obj(t): return open(f"{d}/s_a_{t}.o", "rb").read()
def need(ok, msg):
    if not ok: sys.exit(f"FAIL: p161 literals {msg}")
for t in ("amd64_sysv", "arm64"):
    b = obj(t)
    shoff, = struct.unpack_from("<Q", b, 0x28)
    shnum, = struct.unpack_from("<H", b, 0x3c)
    secs = [struct.unpack_from("<IIQQQQIIQQ", b, shoff + i * 64) for i in range(shnum)]
    pools = {i: s for i, s in enumerate(secs) if s[2] & 0x10}
    need(sorted(s[9] for s in pools.values()) == [40, 56, 64, 128], f"{t} entry sizes")
    for i, s in pools.items():
        need(s[1] == 1 and s[2] == 0x12 and s[5] % s[9] == 0 and s[8] == 8, f"{t} pool section {s}")
        need(not any(r[1] == 4 and r[7] == i for r in secs), f"{t} relocation in a pool")
    # Only the literal over the largest entry size keeps its name.
    need(b.count(b"pion_str_h") == 2, f"{t} literal names")
for t in ("arm64_apple",):
    b = obj(t)
    need(b.count(b"\0lpion_str_h") == 18 and b.count(b"pion_str_h") == 18, f"{t} literal names")
for t in ("amd64_win", "arm64_win"):
    b = obj(t)
    names = [x for x in b.split(b"\0") if x.startswith(b".s")]
    k = int.from_bytes(hashlib.sha256(b"ab").digest()[:16], "big") << 4
    ab = b".s" + bytes(DIGITS[k >> 6 * i & 63] for i in reversed(range(22)))
    need(b"pion_str_h" not in b and len(set(names)) == len(names) == 18 and ab in names, f"{t} literal names")
PY
lit_link() {
  label=$1 arg=$2
  shift 2
  cc "$TMP_DIR/s_drv.c" "$@" $GC -o "$TMP_DIR/s_$label" 2> "$TMP_DIR/ld_$label.txt" && [ ! -s "$TMP_DIR/ld_$label.txt" ] || {
    echo "FAIL: p161 literals, $label link:" >&2
    cat "$TMP_DIR/ld_$label.txt" >&2
    exit 1
  }
  "$TMP_DIR/s_$label" $arg || { echo "FAIL: p161 literals, $label run" >&2; exit 1; }
}
LIT=""
if [ "$OBJ_OK" = 1 ]; then
  "$QBE" --obj-batch "$TMP_DIR/s_a.ssa" "$TMP_DIR/s_a.o" "$TMP_DIR/s_b.ssa" "$TMP_DIR/s_b.o"
  "$QBE" -o "$TMP_DIR/s_b.s" "$TMP_DIR/s_b.ssa"
  lit_link lit "" "$TMP_DIR/s_a.o" "$TMP_DIR/s_b.o"
  names=$(python3 -S -c 'import sys; print(open(sys.argv[1],"rb").read().count(b"pion_str_h"))' "$TMP_DIR/s_lit")
  case "$(uname -s)" in Darwin) want=0 ;; *) want=1 ;; esac
  [ "$names" -le "$want" ] || { echo "FAIL: p161 literals: $names literal names in the image, want at most $want" >&2; exit 1; }
  ar rcs "$TMP_DIR/libs_b.a" "$TMP_DIR/s_b.o"
  lit_link archive "" "$TMP_DIR/s_a.o" "$TMP_DIR/libs_b.a"
  # Not merged: two copies of a literal are allowed, a wrong one is not.
  lit_link named x "$TMP_DIR/s_a.o" "$TMP_DIR/s_b.s"
  ld -r -o "$TMP_DIR/s_r.o" "$TMP_DIR/s_a.o" "$TMP_DIR/s_b.o"
  lit_link relocatable x "$TMP_DIR/s_r.o"
  # Neither is a shared literal: writable data, and a function `b` only names.
  # A real literal of the same size comes first, so it would set the section.
  W='$pion_str_h0123456789abcdef0123456789abcdef_hdr'
  cat > "$TMP_DIR/w_a.ssa" <<SSA
weak section ".rodata" data \$pion_str_h00000000000000000000000000000000_hdr = align 8 { w 0, w 0, w 1, h 1, h 3, l 0, l 7, b "literal", b 0 }
weak data $W = align 8 { w 0, w 0, w 1, h 1, h 3, l 0, l 7, b "mutable", b 0 }
weak function w \$pion_str_helper() {
@start
	ret 37
}
export function w \$wr_a() {
@start
	storew 5, $W
	%r =w call \$pion_str_helper()
	ret %r
}
SSA
  cat > "$TMP_DIR/w_b.ssa" <<SSA
weak section ".rodata" data \$pion_str_h00000000000000000000000000000000_hdr = align 8 { w 0, w 0, w 1, h 1, h 3, l 0, l 7, b "literal", b 0 }
weak data $W = align 8 { w 0, w 0, w 1, h 1, h 3, l 0, l 7, b "mutable", b 0 }
export function w \$wr_b() {
@start
	%v =w loadw $W
	%r =w call \$pion_str_helper()
	%s =w add %v, %r
	ret %s
}
SSA
  printf 'int wr_a(void), wr_b(void);\nint main(void) { return wr_a() == 37 && wr_b() == 42 ? 0 : 1; }\n' > "$TMP_DIR/w_drv.c"
  "$QBE" --obj-batch "$TMP_DIR/w_a.ssa" "$TMP_DIR/w_a.o" "$TMP_DIR/w_b.ssa" "$TMP_DIR/w_b.o"
  cc "$TMP_DIR/w_drv.c" "$TMP_DIR/w_a.o" "$TMP_DIR/w_b.o" $GC -o "$TMP_DIR/w_run" && "$TMP_DIR/w_run" || {
    echo "FAIL: p161 literal-like names: writable data or function" >&2
    exit 1
  }
  LIT=", shared literals: objects, archive, named + pooled, ld -r, literal-like names"
  if [ "$(uname -s)" != Darwin ] && command -v ld.lld >/dev/null 2>&1; then
    lit_link lld "" -fuse-ld=lld "$TMP_DIR/s_a.o" "$TMP_DIR/s_b.o"
    lit_link lld_O0 x -fuse-ld=lld -Wl,-O0 "$TMP_DIR/s_a.o" "$TMP_DIR/s_b.o"
    LIT="$LIT, lld, lld -O0"
  fi
fi
echo "PASS: p161_qbe_weak_rodata (parse + 7-target text / 5-target --obj linkage + host one-copy link: asm$([ "$OBJ_OK" = 1 ] && echo ', --obj, mixed')$X64$LIT)"
