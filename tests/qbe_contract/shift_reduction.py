"""Check where amd64 shifts and compare the emitted reductions with scalar C."""
import pathlib
import platform
import re
import subprocess
import sys


qbe, tmp, cc = sys.argv[1], pathlib.Path(sys.argv[2]), sys.argv[3]
source = tmp / 'reduce.ssa'
obj = tmp / 'reduce.o'
functions = {}
checks = []


def case(name, cls='l', *, op='xor', shift='shr', k='29', seed='%init',
         bypass=None, observe=None, swap=False, sink=False,
         word_cls=None, result_cls=None, invert=False, reread=''):
    typ = 'uint64_t' if cls == 'l' else 'uint32_t'
    functions[name] = sink
    watch = f'store{cls} %{observe}, %ptr' if observe else ''
    skip = seed if bypass is None else bypass
    word_cls, result_cls = word_cls or cls, result_cls or cls
    edges = '@end, @body' if invert else '@body, @end'
    # A reassigned accumulator, as the compiler writes one: QBE numbers its phi
    # after the shift, and GVN then leaves the shift as the first operand.
    init, acc, update, result = (
        (f'%a ={cls} copy {seed}', '', '%a', '%a') if swap else
        ('', f'%a ={cls} phi @start {seed}, @body %update', '%update', '%res'))
    lhs, rhs = ('%part', '%a') if swap else ('%a', '%part')
    res = '' if swap else f'%res ={result_cls} phi @body %update, @start {skip}'
    ssa.write(f"""
export function {result_cls} ${name}({word_cls} %x, w %n, {cls} %init, w %amount, l %ptr) {{
@start
    {init}
    %go =w csgtw %n, 0
    jnz %go, @body, @end
@body
    %i =w phi @start 0, @body %inc
    %word ={word_cls} phi @body %value, @start %x
    {acc}
    %mul ={word_cls} mul %word, 1664525
    %value ={word_cls} add %mul, 1013904223
    %part ={word_cls} {shift} %value, {k}
    {update} ={cls} {op} {lhs}, {rhs}
    {watch}
    %inc =w add %i, 1
    %again =w {'csgew' if invert else 'csltw'} %inc, %n
    jnz %again, {edges}
@end
    {res}
    {reread}
    ret {result}
}}
""")
    if sink:
        binary = '^' if op == 'xor' else '|'
        checks.append(f"""
    {{
        extern {typ} {name}({typ}, int, {typ}, int, void *);
        {typ} a = {seed.replace('%init', 'init')}, v = x;
        for (int j = 0; j < n; j++) {{
            v = v * 1664525u + 1013904223u;
            a {binary}= v >> {k};
        }}
        if ({name}(x, n, init, 0, 0) != a) return {len(checks) + 1};
    }}
""")


with source.open('w') as ssa:
    case('xor_zero', seed='0', sink=True)
    case('xor_seed', 'w', k='31', swap=True, sink=True)
    case('or_seed', k='63', op='or', sink=True)
    case('or_const', 'w', k='1', op='or', seed='42', swap=True, sink=True)
    case('high_seed', seed='4294967296', sink=True)
    case('inverted', invert=True, sink=True)
    case('arithmetic', shift='sar')
    case('left', shift='shl')
    for value in ('add', 'sub', 'and'):
        case('no_' + value, op=value)
    case('wide_shift', 'w', word_cls='l')
    case('narrow_result', result_cls='w')
    case('second_result', reread='%twice =l phi @start 5, @body %update\n    storel %twice, %ptr')
    case('variable', k='%amount')
    case('different_seed', bypass='0')
    for value in ('a', 'update', 'part'):
        case('see_' + value, observe=value)

for target in ('amd64_sysv', 'amd64_win', 'amd64_apple'):
    args = [qbe, '-K', '-t', target]
    debug = subprocess.check_output(args + ['-d', 'I', str(source)], stderr=subprocess.STDOUT, text=True)
    for name, sink in functions.items():
        fn = debug.split(f'**** Function {name} ****', 1)[1].split('}', 1)[0]
        body, end = fn.split('@body\n', 1)[1].split('\n@end\n', 1)
        for block, expected in [(body, not sink), (end, sink)]:
            if bool(re.search(r'\b(shl|shr|sar) ', block)) != expected:
                sys.exit(f'{target} {name}: misplaced shift\n{fn}')
    subprocess.run(args + ['-o', str(tmp / 'reduce.s'), str(source)], check=True)
    if target != 'amd64_apple':
        subprocess.run(args + ['--obj', '-o', str(obj), str(source)], check=True)
    if target == 'amd64_sysv' and platform.system() == 'Linux' and platform.machine() == 'x86_64':
        c = tmp / 'reduce.c'
        c.write_text("""
#include <stdint.h>
int main(void) {
    uint64_t x = 0, init = UINT64_MAX;
    for (int i = 0; i < 2048; i++) {
        int n = (i % 131) - 2;
        x = x * 6364136223846793005ULL + 1442695040888963407ULL;
        init ^= x;
""" + ''.join(checks) + """
    }
    return 0;
}
""")
        exe = tmp / 'reduce'
        subprocess.run([cc, '-o', str(exe), str(c), str(obj)], check=True)
        subprocess.run([str(exe)], check=True, timeout=5)
print('[PASS] amd64 shift reductions, including zero trips, bypass values and other uses')
