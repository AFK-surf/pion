"""Generate random QBE SSA functions for differential fuzzing.

Usage: python3 -I scripts/fuzz-qbe-gen.py <seed> <count> <out.ssa>
"""
import random,sys
seed=int(sys.argv[1]); N=int(sys.argv[2]); R=random.Random(seed)
out=[]
KL=[0,1,-1,2,3,5,7,8,16,31,32,63,64,127,128,255,256,1023,4096,2147483647,-2147483648,4294967295,9223372036854775807,-9223372036854775808]
CW=['ceqw','cnew','csgew','csgtw','cslew','csltw','cugew','cugtw','culew','cultw']
CL=[c[:-1]+'l' for c in CW]
class F:
    def __init__(s,k): s.k=k; s.n=0; s.b=[]; s.l=['%a','%b']; s.w=[]; s.nb=0; s.cur='@start'
    def t(s): s.n+=1; return f'%t{s.n}'
    def e(s,x): s.b.append('\t'+x)
    def L(s):
        return R.choice(s.l[-6:]) if R.random()<.7 else R.choice(s.l)
    def W(s):
        if not s.w or R.random()<.2:
            v=s.t(); s.e(f'{v} =w copy {s.L()}'); s.w.append(v)
        return R.choice(s.w[-5:])
    def lc(s): return s.L() if R.random()<.6 else str(R.choice(KL))
    def wc(s): return s.W() if R.random()<.6 else str(R.choice([0,1,-1,2,31,32,63,255,2147483647,-2147483648]))
    def alu(s):
        if R.random()<.6:
            op=R.choice(['add','sub','mul','and','or','xor','shl','shr','sar','neg','clz','ctz','bswap'])
            x=s.L(); v=None
            if op in('neg','clz','ctz','bswap'): r=f'l {op} {x}'
            elif op in('shl','shr','sar'): r=f'l {op} {x}, {R.randrange(64)}' if R.random()<.7 else None
            else: r=f'l {op} {x}, {s.lc()}'
            if r is None:
                m=s.t(); s.e(f'{m} =w and {s.W()}, 63'); r=f'l {op} {x}, {m}'
            v=s.t(); s.e(f'{v} ={r}'); s.l.append(v)
        else:
            op=R.choice(['add','sub','mul','and','or','xor','shl','shr','sar','neg','clz','ctz','bswap'])
            x=s.W()
            if op in('neg','clz','ctz','bswap'): r=f'w {op} {x}'
            elif op in('shl','shr','sar'): r=f'w {op} {x}, {R.randrange(32)}'
            else: r=f'w {op} {x}, {s.wc()}'
            v=s.t(); s.e(f'{v} ={r}'); s.w.append(v)
    def cmp(s):
        v=s.t()
        k=R.choice('wl')
        if R.random()<.45:
            z=(s.W() if k=='w' else s.L()); a=(z,'0') if R.random()<.8 else ('0',z); op=R.choice(['cne','cne','ceq'])+k
        else:
            a=(s.W(),s.wc()) if k=='w' else (s.L(),s.lc()); op=R.choice(CW if k=='w' else CL)
        rc=R.choice('wl'); s.e(f'{v} ={rc} {op} {a[0]}, {a[1]}'); return v,rc,a
    def mask(s):
        v,rc,a=s.cmp(); k=rc
        if rc=='w' and R.random()<.5:
            x=s.t(); s.e(f'{x} =l {R.choice(["extuw","extsw"])} {v}'); v=x; k='l'
        m=s.t(); s.e(f'{m} ={k} neg {v}' if R.random()<.5 else f'{m} ={k} sub 0, {v}')
        if R.random()<.3: s.alu()
        o=(s.lc() if k=='l' else s.wc())
        r=s.t(); s.e(f'{r} ={k} and '+(f'{o}, {m}' if R.random()<.5 else f'{m}, {o}'))
        (s.l if k=='l' else s.w).append(r); s.last=(r,k)
    def clz(s):
        k=R.choice('wl'); x=s.L() if k=='l' else s.W()
        if R.random()<.1: x=str(R.choice([0,1,255,-1]))
        c=s.t(); s.e(f'{c} ={k} clz {x}'); kk=k
        if k=='l' and R.random()<.5:
            kk='w'
            if R.random()<.5: d=s.t(); s.e(f'{d} =w copy {c}'); c=d
        n=31 if k=='w' else 63
        if R.random()<.1: n=94-n
        r=s.t(); q=R.random()
        s.e(f'{r} ={kk} '+(f'xor {c}, {n}' if q<.4 else f'xor {n}, {c}' if q<.55 else f'sub {n}, {c}' if q<.9 else f'sub {c}, {n}'))
        (s.l if kk=='l' else s.w).append(r); s.last=(r,kk)
    def addr(s):
        # an address inside the 4096-byte buffer: 2048 + small index*scale + small offset
        i=s.t(); s.e(f'{i} =l and {s.L()}, {R.choice([31,63,15])}')
        base=s.t(); s.e(f'{base} =l add %p, 2048') if R.random()<.6 else s.e(f'{base} =l add $buf, 2048')
        c1=R.randrange(-40,41); j=s.t()
        s.e(f'{j} =l {R.choice(["sub","sub","add"])} {i}, {c1}')
        sc=R.choice([1,2,4,8,3]); sh={1:0,2:1,4:2,8:3}.get(sc)
        q=s.t()
        if sc==1: q=j
        elif sh is not None and R.random()<.5: s.e(f'{q} =l shl {j}, {sh}')
        else: s.e(f'{q} =l mul {j}, {sc}')
        a=s.t(); s.e(f'{a} =l {R.choice(["add","add","add","sub"])} {base}, {q}')
        c2=R.randrange(-200,201); d=s.t(); s.e(f'{d} =l {R.choice(["sub","sub","add"])} {a}, {c2}')
        if R.random()<.2: s.l.append(j)
        return R.choice([d,d,d,a])
    def mem(s):
        a=s.addr()
        if R.random()<.45:
            op=R.choice(['storeb','storeh','storew','storel']); s.e(f'{op} {s.L() if op=="storel" else s.W()}, {a}')
        else:
            op,k=R.choice([('loadsb','l'),('loadub','l'),('loadsh','l'),('loaduh','l'),('loadsw','l'),('loaduw','l'),('loadl','l'),('loadsb','w'),('loadub','w'),('loadw','w')])
            v=s.t(); s.e(f'{v} ={k} {op} {a}'); (s.l if k=='l' else s.w).append(v)
    def branch(s):
        # jump on a value that a flag-setting instruction has just made
        q=R.random(); s.last=None
        if q<.35: s.clz()
        elif q<.6: s.mask()
        else:
            k=R.choice('wl'); v=s.t(); op=R.choice(['and','or','xor','add','sub'])
            s.e(f'{v} ={k} {op} '+(f'{s.L()}, {s.lc()}' if k=='l' else f'{s.W()}, {s.wc()}')); (s.l if k=='l' else s.w).append(v); s.last=(v,k)
        c,k=s.last
        if k=='l':
            z=s.t(); s.e(f'{z} =w cnel {c}, 0'); c=z
        s.nb+=1; n=s.nb
        s.b.append(f'\tjnz {c}, @t{n}, @f{n}')
        keep=(list(s.l),list(s.w))
        s.b.append(f'@t{n}'); [s.step(False) for _ in range(R.randrange(0,3))]; x=s.L(); s.b.append(f'\tjmp @j{n}'); s.l,s.w=list(keep[0]),list(keep[1])
        s.b.append(f'@f{n}'); [s.step(False) for _ in range(R.randrange(0,3))]; y=s.L(); s.b.append(f'\tjmp @j{n}'); s.l,s.w=list(keep[0]),list(keep[1])
        v=s.t(); s.b.append(f'@j{n}'); s.e(f'{v} =l phi @t{n} {x}, @f{n} {y}'); s.l.append(v)
    def loop(s):
        s.nb+=1; n=s.nb; pre=f'@p{n}'; st=R.choice([1,2,4,8]); cnt=R.randrange(3,30)
        s.b.append(f'\tjmp {pre}'); s.b.append(pre); s.b.append(f'\tjmp @l{n}'); s.b.append(f'@l{n}')
        i,j,h,h2,a,v,c=[s.t() for _ in range(7)]; x=s.L()
        s.e(f'{i} =l phi {pre} {cnt*st}, @l{n} {j}'); s.e(f'{h} =l phi {pre} {x}, @l{n} {h2}')
        s.e(f'{j} =l sub {i}, {st}')
        off=R.randrange(0,300); pb=s.t(); s.e(f'{pb} =l add %p, 1024'); b=s.t(); s.e(f'{b} =l add {pb}, {j if R.random()<.7 else i}'); s.e(f'{a} =l {R.choice(["add","sub"])} {b}, {off}')
        if R.random()<.5: s.e(f'{v} =l {R.choice(["loadub","loadsb","loaduw","loadl"])} {a}')
        else: s.e(f'{v} =l loadub {a}')
        m=s.t(); s.e(f'{m} =l mul {h}, 31'); s.e(f'{h2} =l add {m}, {v}')
        s.e(f'{c} =w cnel {j}, 0'); s.b.append(f'\tjnz {c}, @l{n}, @x{n}'); s.b.append(f'@x{n}'); s.l.append(h2)
    def step(s,top=True):
        r=R.random()
        if r<.30: s.alu()
        elif r<.50: s.mask()
        elif r<.66: s.clz()
        elif r<.86 or not top: s.mem()
        elif r<.96: s.branch()
        else: s.loop()
    def done(s):
        for _ in range(R.randrange(4,13)): s.step()
        h=s.t(); s.e(f'{h} =l copy 7')
        for v in s.l[-8:]:
            m=s.t(); s.e(f'{m} =l mul {h}, 1000003'); h=s.t(); s.e(f'{h} =l xor {m}, {v}')
        for v in s.w[-5:]:
            z=s.t(); s.e(f'{z} =l extuw {v}'); m=s.t(); s.e(f'{m} =l mul {h}, 1000003'); h=s.t(); s.e(f'{h} =l xor {m}, {z}')
        return f'export function l $f{s.k}(l %a, l %b, l %p) {{\n@start\n'+'\n'.join(s.b)+f'\n\tret {h}\n}}\n'
for k in range(N): out.append(F(k).done())
with open(sys.argv[3],'w',encoding='utf-8',newline='\n') as f:
    f.write('\n'.join(out))
