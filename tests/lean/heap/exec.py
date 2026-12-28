#!/usr/bin/env python3
"""exec.py <repo> <extracted> <out> <package>..: the heap semantics and extracted packages as
Lean files that can be run.

<extracted> holds the `Pt` and `Px` that `pionc extract-lean --heap` wrote. <out> gets the same
code as modules `HeapExec.*`, compiled against `Tree.lean`, and `HeapCases.lean`, which prints the
result of every `pub fn c_*()` of the packages; `runner.py` compares it with the native one. What
has no value to compute is replaced below; each replacement must match once, so that a change of the
original shows up here. `CSide.lean` is copied.
"""
import re
import sys
from pathlib import Path

repo, src, out = map(Path, sys.argv[1:4])
here = Path(__file__).parent
sem = repo / "lean/PionLean/Sem"
mod = out / "HeapExec"
mod.mkdir(parents=True, exist_ok=True)


def cut(text, start, end):
    a = text.index(start)
    return text[a:text.index(end, a)]


def swap(text, old, new):
    assert text.count(old) == 1, (old, text.count(old))
    return text.replace(old, new)


consts = 0


def runnable(text):
    """A constant's address is its number, which `Rt.initCell` maps to the cell."""
    def const(m):
        global consts
        consts += 1
        return f"def {m[1]} : Addr := ⟨{2 ** 40 + consts}⟩"
    text = re.sub(r"^opaque (\S+) : Addr$", const, text, flags=re.M)
    text = re.sub(r"^noncomputable section$", "section", text, flags=re.M)
    text = text.replace("import PionLean.Sem.Tactics\n", "")
    text = re.sub(r"^import PionLean\.Sem\.", "import HeapExec.", text, flags=re.M)
    text = re.sub(r"^import (P[tx]\.)", r"import HeapExec.\1", text, flags=re.M)
    return text.replace("open Aeneas.Data.Coinductive\n", "open HeapExec\n")


for name in ("Tree", "Run"):
    (mod / f"{name}.lean").write_text((here / f"{name}.lean").read_text())

lang = (sem / "Lang.lean").read_text()
tactics = (sem / "Tactics.lean").read_text()
(mod / "Lang.lean").write_text(
    "import HeapExec.Tree\nimport PionLean.Sem.Value\n"
    "namespace PionLean.Sem\nopen HeapExec\nopen Aeneas.Data.Coinductive (Effect)\n\n"
    + cut(lang, "/-! ## 1. Effect signature", "/-! ### `ITree` unfolding")
    + cut(tactics, "theorem Codec.encode_inj", "theorem pionM_bind_assoc")
    + cut(tactics, "/-! ## 2. Typed `PionM` heap", "@[simp] theorem bindTid_ubM")
    + "end PionLean.Sem\n")

(mod / "Extract.lean").write_text(runnable((sem / "Extract.lean").read_text()))

rt = runnable((sem / "Rt.lean").read_text())
rt = swap(rt, "opaque prim (β : Type) [Inhabited β] (f : String) (args : List Val) : β",
          "def prim (β : Type) [Inhabited β] (f : String) (_ : List Val) : β := panic! f")
rt = swap(rt, "  if a.loc = x.loc then pure () else never",
          '  (extE "name" [.loc x.loc, .loc a.loc]).bind fun _ => pure ()')
rt = swap(rt, "(← chooseM (List κ) fun xs => xs.Perm ks)", "ks")
rt = swap(rt, "← chooseM (Option Aeneas.Std.U64) fun k => k = none → n = 0", "← pure (some 0#u64)")
rt = swap(rt, "  return if ← chooseM Bool fun _ => True then x else none", "  return x")
(mod / "Rt.lean").write_text(rt)

for f in sorted([*(src / "Pt").rglob("*.lean"), *(src / "Px").rglob("*.lean")]):
    dest = mod / f.relative_to(src)
    dest.parent.mkdir(parents=True, exist_ok=True)
    text = runnable(f.read_text()).replace("import HeapExec.Rt\n", "import HeapExec.Run\n")
    dest.write_text(text.replace("chooseM Bool fun _ => True", "HeapExec.devBuild"))

roots = {}
for f in sorted((mod / "Px").glob("*.lean")):
    roots[f.stem.lower()] = f"HeapExec.Px.{f.stem}", re.search(r"^def Px\.(\S+)\.table ", f.read_text(), re.M)[1]

lines = ["import HeapExec.Run"] + [f"import {r}" for r, _ in roots.values()] + ["open PionLean.Sem HeapExec", "", "#eval do"]
for pkg in map(Path, sys.argv[4:]):
    name = re.search(r'^name = "([^"]+)"', (pkg / "pion.toml").read_text(), re.M)[1].split("/")[-1]
    ns = "Px." + roots[name.replace("_", "")][1]
    for case, world in re.findall(r"^pub fn c_(\w+)\((world)?", (pkg / "src/lib.pion").read_text(), re.M):
        lines.append(f'  report "{name}.{case}" {str(case.startswith("dev_")).lower()} {ns}.table do return Codec.encode (← (do {ns}.start; {ns}.c_{case}{" ()" if world else ""}))')
(out / "HeapCases.lean").write_text("\n".join(lines) + "\n")
(out / "CSide.lean").write_text((here / "CSide.lean").read_text())
