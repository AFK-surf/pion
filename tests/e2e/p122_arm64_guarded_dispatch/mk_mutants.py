#!/usr/bin/env python3
"""Write one main_mutants.c with a single guard selected by P122_MUT.
Usage: mk_mutants.py main.c outdir. Print the eight selectors for the runner.
"""
import sys

src, out = sys.argv[1:3]
s = open(src).read()
guards = {
    'len': ('\tif (b->nins > 16)\n\t\treturn 0;',
            '\tif (!p122_mut("len") && b->nins > 16)\n\t\treturn 0;'),
    'call': ('b->ins[j].op == Ocall || ', '(!p122_mut("call") && b->ins[j].op == Ocall) || '),
    'big': ('t->njtbl <= MaxTable && ', '(p122_mut("big") || t->njtbl <= MaxTable) && '),
    'shared': ('t->npred == 1', '(p122_mut("shared") || t->npred == 1)'),
    'npred': ('head->npred < 3', 'head->npred < (p122_mut("npred") ? 2 : 3)'),
    'loop': ('head->loop <= 1 || ', '(!p122_mut("loop") && head->loop <= 1) || '),
}


def require(name, a, count=1):
    if s.count(a) != count:
        raise SystemExit(f'FAIL: p122 mutant {name}: {a!r} found {s.count(a)} times in {src}')


for name, (a, b) in guards.items():
    require(name, a)
# Both cap mutants share the same enum and its sole use.
for name in ('sites23', 'sites25'):
    require(name, 'MaxSites = 24')
    require(name, 'sites<MaxSites')
    require(name, 'MaxSites', 2)

for a, b in guards.values():
    s = s.replace(a, b)
s = s.replace('sites<MaxSites',
              'sites<(p122_mut("sites23") ? 23 : p122_mut("sites25") ? 25 : MaxSites)')
helper = """
#include <stdlib.h>
#include <string.h>
static int p122_mut(const char *name)
{
    const char *m = getenv("P122_MUT");
    return m && strcmp(m, name) == 0;
}
"""
open(f'{out}/main_mutants.c', 'w').write(helper + s)
print(*guards, 'sites23', 'sites25')
