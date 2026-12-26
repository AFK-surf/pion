"""Check native ELF backedges after linking at four different offsets."""
from pathlib import Path
import re
import subprocess
import sys

qbe, tmp = sys.argv[1:]
root = Path(tmp)
sizes = [*range(16), 35, 38, 40, 48, 65]
il = []
driver = ["unsigned char buf[1000];", "int main(void) {"]
for n in sizes:
    # Vary the body past rel8 range with dependent register adds.
    body = []
    val = "%i"
    for j in range(n):
        body.append(f"    %v{j} =w add {val}, %x")
        val = f"%v{j}"
    ops = "\n".join(body)
    il.append(f"""export function w $probe{n}(l %p, w %x) {{
@entry
    jmp @loop
@loop
    %i =w phi @entry 0, @loop %next
    %ix =l extuw %i
    %ptr =l add %p, %ix
{ops}
    storeb {val}, %ptr
    %next =w add %i, 1
    %again =w csltw %next, 1000
    jnz %again, @loop, @done
@done
    ret %next
}}
""")
    driver.extend([f"extern int probe{n}(unsigned char *, int);",
                   f"if (probe{n}(buf, 3) != 1000) return 1;",
                   f"for (int i=0; i<1000; i++) if (buf[i] != (unsigned char)(i+{3*n})) return 2;"])
# Compare 1000 bytes, with an early exit and a relocation after the loop.
il.append("""export function w $probe1000(l %a, l %b) {
@entry
    jmp @loop
@loop
    %i =w phi @entry 0, @step %next
    %ix =l extuw %i
    %p =l add %a, %ix
    %q =l add %b, %ix
    %x =w loadub %p
    %y =w loadub %q
    %same =w ceqw %x, %y
    jnz %same, @step, @fail
@step
    %next =w add %i, 1
    %again =w csltw %next, 1000
    jnz %again, @loop, @done
@done
    %ok =w loadw $success
    ret %ok
@fail
    ret 0
}
""")
driver.append("""
extern int probe1000(unsigned char *, unsigned char *);
unsigned char other[1000];
for (int i=0; i<1000; i++) other[i] = buf[i];
if (probe1000(buf, other) != 7) return 3;
other[999] ^= 1;
return probe1000(buf, other) != 0;
}
int success = 7;
""")
expected = {*sizes, 1000}
(root / "loops.ssa").write_text("".join(il))
(root / "driver.c").write_text("\n".join(driver))
subprocess.check_call([qbe, "-t", "amd64_sysv", "--obj", "-o", root / "loops.o", root / "loops.ssa"])
subprocess.check_call(["cc", "-c", "driver.c"], cwd=root)

bad = []
for shift in (0, 8, 16, 24):
    (root / "shift.s").write_text(f'.text\n.balign 32\n.fill {shift},1,0x90\n.section .note.GNU-stack,"",@progbits\n')
    subprocess.check_call(["cc", "-c", "shift.s"], cwd=root)
    subprocess.check_call(["cc", "shift.o", "loops.o", "driver.o", "-o", "loops"], cwd=root)
    subprocess.check_call(["./loops"], cwd=root, timeout=5)
    asm = subprocess.check_output(["objdump", "-dw", "loops"], cwd=root, text=True)
    seen = set()
    failures = []
    widths = set()
    probe = None
    for line in asm.splitlines():
        if line.endswith(">:"):
            probe = re.fullmatch(r"[0-9a-f]+ <probe(\d+)>:", line)
            prev = None
        if not probe:
            continue
        parts = line.split("\t")
        if len(parts) < 3:
            continue
        pc = int(parts[0].strip().rstrip(":"), 16)
        op = parts[2].split()
        if op[0].startswith("j") and op[0] != "jmp" and int(op[1], 16) <= pc:
            if not prev or not prev[1].startswith(("cmp", "test", "add", "sub", "and", "inc", "dec")):
                raise SystemExit(f"missing fused predecessor: {prev} {line}")
            width = len(parts[1].split())
            widths.add(width)
            seen.add(int(probe[1]))
            if prev[0] // 32 != (pc + width) // 32:
                failures.append(f"{probe[0]} [{prev[0]:#x},{pc+width:#x})")
        prev = pc, op[0]
    if seen != expected or widths != {2, 6}:
        raise SystemExit(f"incomplete backedge coverage: {seen}, widths={widths}")
    print(f"shift={shift} probes={len(seen)} crossing/ending={len(failures)}")
    bad.extend(failures)
if bad:
    raise SystemExit("\n".join(bad))
