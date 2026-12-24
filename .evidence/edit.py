import re, sys
p, kind = sys.argv[1:3]
s = open(p).read()
if kind == "nocharge":
    a = "#if defined(PION_MODEL_CHECK) || defined(PION_TEST_NO_SLAB) || (SIZE_MAX <= 0xFFFFFFFFu)\n#define pion_heap_charge(add)"
    assert s.count(a) == 1
    s = s.replace(a, "#if 1\n#define pion_heap_charge(add)")
elif kind == "nooffset":
    c = "#if !(defined(PION_LARGE_VM) || defined(PION_TEST_NO_SLAB) || defined(PION_MODEL_CHECK) || (SIZE_MAX <= 0xFFFFFFFFu))"
    d = "#elif defined(PION_TEST_NO_SLAB) || defined(PION_MODEL_CHECK) || (SIZE_MAX <= 0xFFFFFFFFu)\n    pion_rt_free(hdr);"
    assert s.count(c) >= 2 and s.count(d) == 1, (s.count(c), s.count(d))
    s = s.replace(c, "#if 0").replace(d, "#elif 1\n    pion_rt_free(hdr);")
elif kind == "noattr":
    s, n = re.subn(r'__attribute__\(\(optimize\("O[sz2]"\)\)\)', "", s)
    assert n
else:
    sys.exit("unknown edit " + kind)
open(p, "w").write(s)
