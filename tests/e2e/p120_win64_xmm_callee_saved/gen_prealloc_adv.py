"""Generate Win64 outgoing-arg preallocation & aggregate ABI adversarial tests.

usage: python3 -E gen_prealloc_adv.py OUT_DIR

Writes OUT_DIR/{adv.ssa,adv_expect.txt,adv_drv.c} covering:
  - dead dynamic allocs eliminated after ABI (blit 0 / empty struct) -> must
    keep %rbp frame and never hit emit.c:661 assert(e->fp == RBP)
  - 1/2/4/8-byte structs on stack (args 5..8) and in registers with live
    alloc16 local and adjacent poison bytes (8-byte stack slots, exact narrow
    loads, zero overlap with locals)
  - 24-byte indirect aggregate copies (args 1..2 and args 5..6) in both fixed
    %rsp multi-call callers and vararg %rbp callers (16-byte aligned copies)
  - multi-block loops, 7 incoming stack args, struct return + 9-arg call,
    vararg callers/callees, XMM callee-saved across 7-double calls, recursion,
    and 600-arg (>4096 B) preallocated outgoing area with chkstk.
"""
import os
import sys

N_BIG = 600


def main():
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)

    ssa = [
        """type :E = { }
type :S1 = { b }
type :S2 = { h }
type :S4 = { w }
type :S8 = { l }
type :S24 = { l, l, l }

# --- 1. Dead dynalloc after ABI (must keep %rbp, no emit.c:661 assert) ---
export function l $adv_dead_blit0_dyn(l %x, l %n) {
@start
\t%p =l alloc16 %n
\tblit %x, %p, 0
\t%c =l call $ext6(l %x, l 2, l 3, l 4, l 5, l 6)
\tret %c
}

export function l $adv_dead_blit0_nonstart(l %x, l %n) {
@start
\tjnz %x, @a, @b
@a
\t%p =l alloc8 16
\tblit %x, %p, 0
\t%c =l call $ext6(l %x, l 2, l 3, l 4, l 5, l 6)
\tret %c
@b
\tret 0
}

export function l $adv_dead_empty_struct(l %x, l %n) {
@start
\t%p =l alloc16 %n
\t%c =l call $ext_empty(:E %p, l %x, l 3, l 4, l 5, l 6)
\tret %c
}

# --- 2. Small structs (1/2/4/8 B) on stack + in regs + live alloc16 local ---
export function l $adv_small_structs_rsp(l %base, l %p1, l %p2, l %p4, l %p8) {
@start
\t%loc =l alloc16 16
\t%loc8 =l add %loc, 8
\tstorel 111111111, %loc
\tstorel 222222222, %loc8
\t%r1 =l call $ext_small_reg(:S1 %p1, :S2 %p2, :S4 %p4, :S8 %p8)
\t%r2 =l call $ext_small_stack(l %base, l 2, l 3, l 4, :S1 %p1, :S2 %p2, :S4 %p4, :S8 %p8)
\t%r3 =l call $ext_small_w3(l %base, l 2, l 3, l 4, :S4 %p4, :S4 %p4, :S4 %p4)
\t%v0 =l loadl %loc
\t%v1 =l loadl %loc8
\t%al =l and %loc, 15
\t%al =l mul %al, 1000000000
\t%t =l add %r1, %r2
\t%t =l add %t, %r3
\t%t =l add %t, %v0
\t%t =l add %t, %v1
\t%t =l add %t, %al
\tret %t
}

export function l $adv_small_structs_vararg(l %base, ...) {
@start
\t%ap =l alloc8 8
\tvastart %ap
\t%p1 =l vaarg %ap
\t%p2 =l vaarg %ap
\t%p4 =l vaarg %ap
\t%p8 =l vaarg %ap
\t%loc =l alloc16 16
\tstorel 333333333, %loc
\t%r =l call $ext_small_stack(l %base, l 2, l 3, l 4, :S1 %p1, :S2 %p2, :S4 %p4, :S8 %p8)
\t%v =l loadl %loc
\t%al =l and %loc, 15
\t%al =l mul %al, 1000000000
\t%t =l add %r, %v
\t%t =l add %t, %al
\tret %t
}

# --- 3. 24-byte indirect aggregate copies (16-byte aligned) in %rsp & vararg ---
export function l $adv_agg24_rsp(l %x) {
@start
\t%loc =l alloc16 16
\tstorel 444444444, %loc
\t%p =l alloc8 24
\t%q =l alloc8 24
\tstorel %x, %p
\t%p8 =l add %p, 8
\tstorel 20, %p8
\t%p16 =l add %p, 16
\tstorel 30, %p16
\tstorel 7, %q
\t%q8 =l add %q, 8
\tstorel %x, %q8
\t%q16 =l add %q, 16
\tstorel 9, %q16
\t%c5 =l call $ext5(l %x, l 2, l 3, l 4, l 5)
\t%c8 =l call $ext8(l %x, l 2, l 3, l 4, l 5, l 6, l 7, l 8)
\t%cr =l call $ext_agg24_reg(:S24 %p, :S24 %q, l 3, l 4)
\t%cs =l call $ext_agg24_stack(l 1, l 2, l 3, l 4, :S24 %p, :S24 %q)
\t%v =l loadl %loc
\t%v0 =l loadl %p
\t%v1 =l loadl %q16
\t%t =l add %c5, %c8
\t%t =l add %t, %cr
\t%t =l add %t, %cs
\t%t =l add %t, %v
\t%t =l add %t, %v0
\t%t =l add %t, %v1
\tret %t
}

export function l $adv_agg24_vararg(l %x, ...) {
@start
\t%ap =l alloc8 8
\tvastart %ap
\t%k =l vaarg %ap
\t%p =l alloc8 24
\t%q =l alloc8 24
\tstorel %x, %p
\t%p8 =l add %p, 8
\tstorel %k, %p8
\t%p16 =l add %p, 16
\tstorel 31, %p16
\tstorel 11, %q
\t%q8 =l add %q, 8
\tstorel %x, %q8
\t%q16 =l add %q, 16
\tstorel %k, %q16
\t%c6 =l call $ext6(l %x, l %k, l 3, l 4, l 5, l 6)
\t%cs =l call $ext_agg24_stack(l 1, l 2, l 3, l 4, :S24 %p, :S24 %q)
\t%t =l add %c6, %cs
\tret %t
}

# --- 4. Multi-block / incoming stack args / sret / vararg / xmm / recursion ---
export function l $adv_loop_mixed(l %x, l %n) {
@start
\t%k0 =l add %x, 11
\t%k1 =l mul %x, 3
@loop
\t%i =l phi @start 0, @next %i1
\t%s =l phi @start 0, @next %s3
\t%c =l call $ext6(l %x, l %i, l %s, l 3, l %k0, l %k1)
\t%s1 =l add %s, %c
\t%o =l and %i, 1
\tjnz %o, @odd, @next0
@odd
\t%c2 =l call $ext9(l %i, l 2, l %k1, l 4, l 5, l %k0, l 7, l 8, l %s1)
\t%s2 =l add %s1, %c2
\tjmp @next
@next0
\t%c3 =l call $ext5(l %i, l %k0, l %k1, l %s1, l 99)
\t%s2b =l add %s1, %c3
@next
\t%s3 =l phi @odd %s2, @next0 %s2b
\t%i1 =l add %i, 1
\t%lt =w csltl %i1, %n
\tjnz %lt, @loop, @end
@end
\t%r =l add %s3, %k0
\t%r =l add %r, %k1
\tret %r
}

export function l $adv_in7_out9(l %a, l %b, l %c, l %d, l %e, l %f, l %g) {
@start
\t%r =l call $ext6(l %g, l %f, l %e, l %d, l %c, l %b)
\t%r2 =l call $ext9(l %a, l %b, l %c, l %d, l %e, l %f, l %g, l %r, l 1)
\t%r3 =l call $ext1(l %r2)
\t%t =l add %r, %r2
\t%t =l add %t, %r3
\t%t =l add %t, %f
\t%t =l add %t, %g
\t%t =l add %t, %a
\tret %t
}

export function l $adv_sret_out9(l %x) {
@start
\t%s =:S24 call $rets24(l %x, l 2, l 3, l 4, l 5, l 6)
\t%a =l loadl %s
\t%s8 =l add %s, 8
\t%b =l loadl %s8
\t%s16 =l add %s, 16
\t%c =l loadl %s16
\t%e =l call $ext9(l %a, l %b, l %c, l 4, l 5, l 6, l 7, l 8, l 9)
\t%a2 =l loadl %s
\t%r =l add %e, %a2
\t%r =l add %r, %b
\t%r =l add %r, %c
\tret %r
}

export function l $adv_vararg_caller(l %n, ...) {
@start
\t%ap =l alloc8 8
\tvastart %ap
\t%v1 =l vaarg %ap
\t%c =l call $ext9(l %v1, l 2, l 3, l 4, l 5, l 6, l 7, l 8, l %n)
\t%v2 =l vaarg %ap
\t%v3 =l vaarg %ap
\t%c2 =l call $ext6(l %v2, l %v3, l %c, l 4, l 5, l 6)
\t%v4 =l vaarg %ap
\t%v5 =l vaarg %ap
\t%r =l add %c, %c2
\t%r =l add %r, %v4
\t%m =l mul %v5, 1000
\t%r =l add %r, %m
\tret %r
}

export function l $adv_call_vararg(l %x) {
@start
\t%a =l call $extv(l 6, ..., l %x, l 2, l 3, l 4, l 5, l 6)
\t%b =d call $extvd(l 5, ..., d d_1.5, d d_2.5, d d_3.5, d d_4.5, d d_5.5)
\t%bi =l dtosi %b
\t%r =l add %a, %bi
\tret %r
}

export function d $adv_xmm_out7(d %a, d %b, d %c, d %d, d %e, d %f) {
@start
\t%m0 =d mul %a, %b
\t%m1 =d mul %c, %d
\t%m2 =d mul %e, %f
\t%m3 =d add %a, %f
\t%m4 =d add %b, %e
\t%m5 =d sub %c, %d
\t%m6 =d mul %m0, %m5
\t%r =d call $extd7(d %a, d %b, d %c, d %d, d %e, d %f, d %m0)
\t%r2 =d call $extd7(d %m1, d %m2, d %m3, d %m4, d %m5, d %m6, d %r)
\t%t =d add %r, %r2
\t%t =d add %t, %m0
\t%t =d add %t, %m1
\t%t =d add %t, %m2
\t%t =d add %t, %m3
\t%t =d add %t, %m4
\t%t =d add %t, %m5
\t%t =d add %t, %m6
\t%t =d add %t, %e
\t%t =d add %t, %f
\tret %t
}

export function l $adv_rec_out6(l %a, l %b, l %c, l %d, l %e, l %f) {
@start
\tjnz %f, @rec, @base
@base
\tret %a
@rec
\t%af =l add %a, %f
\t%f1 =l sub %f, 1
\t%r =l call $adv_rec_out6(l %b, l %c, l %d, l %e, l %af, l %f1)
\t%x =l call $ext6(l %a, l %b, l %c, l %d, l %e, l %f)
\t%r =l add %r, %x
\t%r =l add %r, %e
\t%r =l add %r, %f
\tret %r
}
"""
    ]

    # 5. Huge outgoing area (> 4096 B) -> chkstk + %rsp frame
    big_args = ", ".join(
        f"l %v{i}" if i % 7 == 0 else f"l {i + 1}" for i in range(N_BIG)
    )
    big_lines = ["export function l $adv_big600(l %x) {", "@start"]
    for i in range(0, N_BIG, 7):
        big_lines.append(f"\t%v{i} =l add %x, {i}")
    big_lines.append("\t%a =l call $ext6(l %x, l 2, l 3, l 4, l 5, l 6)")
    big_lines.append(f"\t%b =l call $extbig({big_args})")
    big_lines.append("\t%c =l call $ext6(l %a, l %b, l 3, l 4, l 5, l %x)")
    big_lines.append("\t%r =l add %a, %b")
    big_lines.append("\t%r =l add %r, %c")
    big_lines.append("\tret %r")
    big_lines.append("}")
    ssa.append("\n".join(big_lines) + "\n")

    with open(os.path.join(out, "adv.ssa"), "w", newline="\n") as f:
        f.write("\n".join(ssa))

    expect = [
        "adv_dead_blit0_dyn rbp nosave",
        "adv_dead_blit0_nonstart rbp nosave",
        "adv_dead_empty_struct rbp nosave",
        "adv_small_structs_rsp rsp nosave",
        "adv_small_structs_vararg rbp nosave",
        "adv_agg24_rsp rsp nosave",
        "adv_agg24_vararg rbp nosave",
        "adv_loop_mixed rsp nosave",
        "adv_in7_out9 rsp nosave",
        "adv_sret_out9 rsp nosave",
        "adv_vararg_caller rbp nosave",
        "adv_call_vararg rsp nosave",
        "adv_xmm_out7 rsp",
        "adv_rec_out6 rsp nosave",
        "adv_big600 rsp chkstk nosave",
    ]
    with open(os.path.join(out, "adv_expect.txt"), "w", newline="\n") as f:
        f.write("\n".join(expect) + "\n")

    big_params = ", ".join(f"L a{i}" for i in range(N_BIG))
    big_body = "\n".join(
        f"  s += a{i} * {(i % 13) + 1}; a{i} = -1;" for i in range(N_BIG)
    )
    big_ref_args = ", ".join(
        f"x + {i}" if i % 7 == 0 else f"{i + 1}" for i in range(N_BIG)
    )

    drv = f"""#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef long long L;
struct S1 {{ unsigned char a; }};
struct S2 {{ unsigned short a; }};
struct S4 {{ unsigned int a; }};
struct S8 {{ unsigned long long a; }};
struct S24 {{ L x, y, z; }};

#define SCRIB volatile char pad[64]; memset((void *)pad, 0xA5, sizeof pad);

static int bad;
static int check_agg_align;

L ext1(L a) {{ SCRIB L r = a * 3 + 1; a = -1; return r; }}
L ext5(L a, L b, L c, L d, L e) {{
  SCRIB L r = a + 2*b + 3*c + 4*d + 5*e;
  a = b = c = d = e = -7;
  return r;
}}
L ext6(L a, L b, L c, L d, L e, L f) {{
  SCRIB L r = a + 2*b + 3*c + 4*d + 5*e + 6*f;
  a = b = c = d = e = f = -7;
  return r;
}}
L ext8(L a, L b, L c, L d, L e, L f, L g, L h) {{
  SCRIB L r = a + 2*b + 3*c + 4*d + 5*e + 6*f + 7*g + 8*h;
  a = b = c = d = e = f = g = h = -8;
  return r;
}}
L ext9(L a, L b, L c, L d, L e, L f, L g, L h, L i) {{
  SCRIB L r = a + 2*b + 3*c + 4*d + 5*e + 6*f + 7*g + 8*h + 9*i;
  a = b = c = d = e = f = g = h = i = -9;
  return r;
}}
L ext_empty(void *empty_copy, L a, L b, L c, L d, L e) {{
  SCRIB (void)empty_copy;
  L r = a + 2*b + 3*c + 4*d + 5*e;
  a = b = c = d = e = -7;
  return r;
}}
L ext_small_reg(struct S1 s1, struct S2 s2, struct S4 s4, struct S8 s8) {{
  SCRIB
  L r = (L)s1.a + 3LL * (L)s2.a + 5LL * (L)s4.a + 7LL * (L)s8.a;
  s1.a = 0; s2.a = 0; s4.a = 0; s8.a = 0;
  return r;
}}
L ext_small_stack(L a, L b, L c, L d,
                  struct S1 s1, struct S2 s2, struct S4 s4, struct S8 s8) {{
  SCRIB
  L r = a + 2*b + 3*c + 4*d
      + 11LL * (L)s1.a + 13LL * (L)s2.a + 17LL * (L)s4.a + 19LL * (L)s8.a;
  a = b = c = d = -1;
  s1.a = 0; s2.a = 0; s4.a = 0; s8.a = 0;
  return r;
}}
L ext_small_w3(L a, L b, L c, L d, struct S4 x, struct S4 y, struct S4 z) {{
  SCRIB
  L r = a + 2*b + 3*c + 4*d + 23LL * (L)x.a + 29LL * (L)y.a + 31LL * (L)z.a;
  a = b = c = d = -1;
  x.a = y.a = z.a = 0;
  return r;
}}
L ext_agg24_reg(struct S24 s, struct S24 t, L c, L d) {{
  SCRIB
  if (check_agg_align && (((uintptr_t)&s & 15) != 0 || ((uintptr_t)&t & 15) != 0)) {{
    bad++;
    printf("BAD agg24_reg align: &s=%p &t=%p\\n", (void *)&s, (void *)&t);
  }}
  L r = s.x + 2*s.y + 3*s.z + 5*t.x + 7*t.y + 11*t.z + 13*c + 17*d;
  s.x = t.z = -1;
  return r;
}}
L ext_agg24_stack(L a, L b, L c, L d, struct S24 s, struct S24 t) {{
  SCRIB
  if (check_agg_align && (((uintptr_t)&s & 15) != 0 || ((uintptr_t)&t & 15) != 0)) {{
    bad++;
    printf("BAD agg24_stack align: &s=%p &t=%p\\n", (void *)&s, (void *)&t);
  }}
  L r = a + 2*b + 3*c + 4*d
      + 5*s.x + 7*s.y + 11*s.z + 13*t.x + 17*t.y + 19*t.z;
  s.x = t.z = -1;
  a = b = c = d = -1;
  return r;
}}
struct S24 rets24(L a, L b, L c, L d, L e, L f) {{
  struct S24 s = {{ a + f, b * e, c - d }};
  a = b = c = d = e = f = -1;
  return s;
}}
L extv(L n, ...) {{
  va_list ap;
  L s = 0;
  va_start(ap, n);
  for (L i = 0; i < n; i++) s += (i + 1) * va_arg(ap, L);
  va_end(ap);
  return s;
}}
double extvd(L n, ...) {{
  va_list ap;
  double s = 0;
  va_start(ap, n);
  for (L i = 0; i < n; i++) s += (i + 1) * va_arg(ap, double);
  va_end(ap);
  return s;
}}
double extd7(double a, double b, double c, double d, double e, double f, double g) {{
  SCRIB
  double r = a + 2*b + 3*c + 4*d + 5*e + 6*f + 7*g;
  a = b = c = d = e = f = g = -1;
  return r;
}}
L extbig({big_params}) {{
  L s = 0;
{big_body}
  return s;
}}

extern L adv_dead_blit0_dyn(L, L);
extern L adv_dead_blit0_nonstart(L, L);
extern L adv_dead_empty_struct(L, L);
extern L adv_small_structs_rsp(L, const void *, const void *, const void *, const void *);
extern L adv_small_structs_vararg(L, ...);
extern L adv_agg24_rsp(L);
extern L adv_agg24_vararg(L, ...);
extern L adv_loop_mixed(L, L);
extern L adv_in7_out9(L, L, L, L, L, L, L);
extern L adv_sret_out9(L);
extern L adv_vararg_caller(L, ...);
extern L adv_call_vararg(L);
extern double adv_xmm_out7(double, double, double, double, double, double);
extern L adv_rec_out6(L, L, L, L, L, L);
extern L adv_big600(L);

static L ref_loop(L x, L n) {{
  L k0 = x + 11, k1 = x * 3, s = 0;
  for (L i = 0;;) {{
    s += ext6(x, i, s, 3, k0, k1);
    if (i & 1) s += ext9(i, 2, k1, 4, 5, k0, 7, 8, s);
    else s += ext5(i, k0, k1, s, 99);
    if (++i >= n) break;
  }}
  return s + k0 + k1;
}}
static L ref_in7(L a, L b, L c, L d, L e, L f, L g) {{
  L r = ext6(g, f, e, d, c, b);
  L q = ext9(a, b, c, d, e, f, g, r, 1);
  return r + q + ext1(q) + f + g + a;
}}
static L ref_sret(L x) {{
  struct S24 s = rets24(x, 2, 3, 4, 5, 6);
  return ext9(s.x, s.y, s.z, 4, 5, 6, 7, 8, 9) + s.x + s.y + s.z;
}}
static L ref_vararg(L n, L v1, L v2, L v3, L v4, L v5) {{
  L c = ext9(v1, 2, 3, 4, 5, 6, 7, 8, n);
  L c2 = ext6(v2, v3, c, 4, 5, 6);
  return c + c2 + v4 + v5 * 1000;
}}
static L ref_call_vararg(L x) {{
  return extv(6, x, 2LL, 3LL, 4LL, 5LL, 6LL)
       + (L)extvd(5, 1.5, 2.5, 3.5, 4.5, 5.5);
}}
static double ref_xmm(double a, double b, double c, double d, double e, double f) {{
  double m0 = a*b, m1 = c*d, m2 = e*f, m3 = a+f, m4 = b+e, m5 = c-d, m6 = m0*m5;
  double r = extd7(a, b, c, d, e, f, m0);
  double q = extd7(m1, m2, m3, m4, m5, m6, r);
  return r + q + m0 + m1 + m2 + m3 + m4 + m5 + m6 + e + f;
}}
static L ref_rec(L a, L b, L c, L d, L e, L f) {{
  if (!f) return a;
  return ref_rec(b, c, d, e, a + f, f - 1) + ext6(a, b, c, d, e, f) + e + f;
}}
static L ref_big600(L x) {{
  L a = ext6(x, 2, 3, 4, 5, 6);
  L b = extbig({big_ref_args});
  L c = ext6(a, b, 3, 4, 5, x);
  return a + b + c;
}}

#define CK(name, got, want) do {{ \\
  L g_ = (got), w_ = (want); \\
  if (g_ != w_) {{ bad++; printf("BAD %s: got %lld want %lld\\n", name, g_, w_); }} \\
}} while (0)

int main(void) {{
  unsigned char b1[16]; memset(b1, 0xCC, sizeof b1);
  unsigned char b2[16]; memset(b2, 0xDD, sizeof b2);
  unsigned char b4[16]; memset(b4, 0xEE, sizeof b4);
  struct S8 s8;

  for (L x = -3; x < 40; x += 7) {{
    struct S1 s1 = {{ (unsigned char)(0x30 + (x & 0x1F)) }};
    struct S2 s2 = {{ (unsigned short)(0x1200 + ((x + 17) & 0xFF)) }};
    struct S4 s4 = {{ (unsigned int)(0x01020300U + ((unsigned)(x + 31) & 0xFFU)) }};
    s8.a = 0x0000102030405000ULL + (unsigned long long)(x + 50);
    /* Place narrow payloads right before poison bytes to catch over-wide loads. */
    memcpy(b1 + 7, &s1, 1);
    memcpy(b2 + 6, &s2, 2);
    memcpy(b4 + 4, &s4, 4);

    CK("dead_blit0_dyn", adv_dead_blit0_dyn(x, 32), ext6(x, 2, 3, 4, 5, 6));
    CK("dead_blit0_nonstart", adv_dead_blit0_nonstart(x, 32), x ? ext6(x, 2, 3, 4, 5, 6) : 0);
    CK("dead_empty_struct", adv_dead_empty_struct(x, 32), ext_empty(NULL, x, 3, 4, 5, 6));

    {{
      L want_sr = ext_small_reg(s1, s2, s4, s8)
                + ext_small_stack(x, 2, 3, 4, s1, s2, s4, s8)
                + ext_small_w3(x, 2, 3, 4, s4, s4, s4)
                + 111111111LL + 222222222LL;
      CK("small_structs_rsp",
         adv_small_structs_rsp(x, b1 + 7, b2 + 6, b4 + 4, &s8), want_sr);
      L want_sv = ext_small_stack(x, 2, 3, 4, s1, s2, s4, s8) + 333333333LL;
      CK("small_structs_vararg",
         adv_small_structs_vararg(x, (void *)(b1 + 7), (void *)(b2 + 6), (void *)(b4 + 4), (void *)&s8),
         want_sv);
    }}

    {{
      struct S24 p = {{ x, 20, 30 }}, q = {{ 7, x, 9 }};
      L want_a24 = ext5(x, 2, 3, 4, 5)
                 + ext8(x, 2, 3, 4, 5, 6, 7, 8)
                 + ext_agg24_reg(p, q, 3, 4)
                 + ext_agg24_stack(1, 2, 3, 4, p, q)
                 + 444444444LL + x + 9;
      check_agg_align = 1;
      CK("agg24_rsp", adv_agg24_rsp(x), want_a24);
      check_agg_align = 0;
      struct S24 pv = {{ x, x + 5, 31 }}, qv = {{ 11, x, x + 5 }};
      L want_a24v = ext6(x, x + 5, 3, 4, 5, 6) + ext_agg24_stack(1, 2, 3, 4, pv, qv);
      check_agg_align = 1;
      CK("agg24_vararg", adv_agg24_vararg(x, x + 5), want_a24v);
      check_agg_align = 0;
    }}

    CK("loop_mixed_9", adv_loop_mixed(x, 9), ref_loop(x, 9));
    CK("loop_mixed_1", adv_loop_mixed(x, 1), ref_loop(x, 1));
    CK("in7_out9", adv_in7_out9(x, 2, 3, 4, 5, 60 + x, 700 - x),
       ref_in7(x, 2, 3, 4, 5, 60 + x, 700 - x));
    CK("sret_out9", adv_sret_out9(x), ref_sret(x));
    CK("vararg_caller", adv_vararg_caller(x, 10LL, 20LL, 30LL, 40LL, 50LL + x),
       ref_vararg(x, 10, 20, 30, 40, 50 + x));
    CK("call_vararg", adv_call_vararg(x), ref_call_vararg(x));
    {{
      double g = adv_xmm_out7((double)x, 1.25, -2.5, 3.75, 0.5, (double)x * 0.125);
      double w = ref_xmm((double)x, 1.25, -2.5, 3.75, 0.5, (double)x * 0.125);
      if (g != w) {{ bad++; printf("BAD xmm_out7: got %f want %f\\n", g, w); }}
    }}
    CK("rec_out6", adv_rec_out6(x, 2, 3, 4, 5, 12), ref_rec(x, 2, 3, 4, 5, 12));
    CK("big600", adv_big600(x), ref_big600(x));
  }}
  printf("p120 prealloc_adv bad %d\\n", bad);
  return bad != 0;
}}
"""
    with open(os.path.join(out, "adv_drv.c"), "w", newline="\n") as f:
        f.write(drv)


main()
