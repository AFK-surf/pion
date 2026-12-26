# Third-Party Notices

This repository includes or references the following third-party components.

## Vendored Components

### QBE (`vendor/qbe/`)
- **Upstream**: QBE 1.3 (<https://c9x.me/compile/>)
- **License**: MIT License
- **Copyright**: `© 2015-2026 Quentin Carbonneaux <quentin@c9x.me>`
- **Modifications**: Contains local Pion modifications for ARM64/Mach-O and ELF64 direct object emission, hardware `sqrt` lowering, and peephole optimizations.
- **Full license text**: [`vendor/qbe/LICENSE`](vendor/qbe/LICENSE) (also distributed in release archives as `share/pion/licenses/QBE-LICENSE`).

### XZ Embedded (`compiler/src/cli/xz.pion`)
- **Upstream**: XZ Embedded (<https://tukaani.org/xz/embedded.html>), commit `52f2742ffcc8e19ad8fed94c03b8b16337b28bd0`, by Lasse Collin and Igor Pavlov
- **License**: BSD Zero Clause License (0BSD)
- **Copyright**: `Copyright (C) The XZ Embedded authors and contributors`
- **Modifications**: Carried over from C into Pion. It takes a whole file at once, so it leaves out what lets the original stop in the middle of a chunk, and it knows no filter beside LZMA2.
- **Full license text**:

  > Permission to use, copy, modify, and/or distribute this software for any purpose with or without fee is hereby granted.
  >
  > THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.

## Referenced Benchmarks

### Classic Benchmark Algorithms (`benchmarks/`)
- **Reference**: Classic benchmark kernels (e.g., `nbody`, `binarytrees`, `spectralnorm`, `fannkuchredux`, `mandelbrot`) follow problem specifications from The Computer Language Benchmarks Game (BSD-3-Clause) and are independently reimplemented in this project across Pion and comparison languages.

## External Test/Verification Dependencies (Not Vendored)

### Formal Verification (`lean/`)
The Lean 4 formalization under `lean/` fetches the following external dependencies on demand during testing/verification; they are not vendored into this repository:
- **`AeneasVerif/aeneas`**: Apache License 2.0
- **`mathlib4`**: Apache License 2.0

### Web Typography (`site/web/assets/`)
- **Inter (`inter.woff2`)**: Copyright 2016 The Inter Project Authors (<https://rsms.me/inter/>), licensed under the SIL Open Font License 1.1 (OFL-1.1).
- **JetBrains Mono (`jetbrains-mono.woff2`)**: Copyright 2020 The JetBrains Mono Project Authors (<https://www.jetbrains.com/lp/mono/>), licensed under the SIL Open Font License 1.1 (OFL-1.1).
- **Full license text**: [`site/web/LICENSES/OFL-1.1.txt`](site/web/LICENSES/OFL-1.1.txt) (distributed with generated site outputs at `LICENSES/OFL-1.1.txt`).
