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
#    copy that every code and data reference from both objects resolves to.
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
# reference, a direct code reference and a static pointer table.
for side in a b; do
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
python3 - "$TMP_DIR" <<'PY'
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
	return 0;
}
C
case "$(uname -s)" in
  Darwin) GC="-Wl,-dead_strip"; OBJ_OK=$([ "$(uname -m)" = arm64 ] && echo 1 || echo 0) ;;
  *) GC="-Wl,--gc-sections"; case "$(uname -m)" in x86_64|amd64|aarch64|arm64) OBJ_OK=1 ;; *) OBJ_OK=0 ;; esac ;;
esac
one_copy() {
  n_lit=$(python3 -c 'import sys; print(open(sys.argv[1],"rb").read().count(b"weak-rodata-marker-7f3a"))' "$1")
  n_cs=$(python3 -c 'import sys; print(open(sys.argv[1],"rb").read().count(b"cstr-marker-91c2"))' "$1")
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
echo "PASS: p161_qbe_weak_rodata (parse + 7-target text / 5-target --obj linkage + host one-copy link: asm$([ "$OBJ_OK" = 1 ] && echo ', --obj, mixed'))"
