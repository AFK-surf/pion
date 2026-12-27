import Lake
open Lake DSL

-- Aeneas Lean backend (`AeneasVerif/aeneas` @ 2e3d448828, `backends/lean`),
-- linked into `.deps/aeneas` by `scripts/test-lean.sh` (never committed).
require aeneas from "./.deps/aeneas"

-- Separation logic with a heap, threads and termination (`PionLean.Sem`).
require iris from git "https://github.com/leanprover-community/iris-lean" @ "v4.36.0" / "Iris"

package «pionlean» where
  leanOptions := #[⟨`weak.linter.dupNamespace, false⟩]

@[default_target] lean_lib PionLean
