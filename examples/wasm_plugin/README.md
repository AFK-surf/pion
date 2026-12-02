# Zero-JS-Glue Wasm32 Plugin Example (`SPEC.md` §4.4)

This example demonstrates compiling a real Pion package into a single self-contained `.wasm` plugin with **zero `pion_rt.*` imports** and running the exact same binary across both a browser/Node JS host (no `pion_wasm_rt*.mjs`) and a native non-JIT Rust `wasmi` interpreter host (compatible with iOS and other W^X environments where JIT is prohibited).

## Build the Plugin

```sh
pionc build --release --target wasm32 --wasm-plugin examples/wasm_plugin/plugin -o /tmp/plugin.wasm
```

What `--wasm-plugin` produces:
- **Zero `pion_rt.*` imports** (no `__pion_rt_abi_v3`, no panic/container/heap JS shims). The only imports in this example are the plugin's own `#wasm_import("host", "log")` and `#wasm_import("host", "kv_get")`.
- **Canonical memory exports**: `memory`, `pion_plugin_alloc(size: i32) -> i32`, and `pion_plugin_free(ptr: i32)` backed by Pion's unified pure-Wasm slab/large allocator and self-initialized by Section 8 (`start`).
- **Deterministic traps**: `panic`, out-of-bounds checks, `debug_assert`, and invalid `Bytes::new` lower to Wasm `unreachable` traps with Wasm32 RC barriers (`SPEC.md` §1).

## Run on Both Hosts

```sh
# 1. Zero-glue JS host (plain WebAssembly.Instance, no pion_wasm_rt*.mjs)
node examples/wasm_plugin/hosts/js/run.mjs /tmp/plugin.wasm

# 2. Native non-JIT interpreter host (Rust wasmi: fuel metering + 4 MiB StoreLimits + bidirectional alloc)
CARGO_TARGET_DIR=/tmp/pion_wasmi_target \
  cargo run --release --manifest-path examples/wasm_plugin/hosts/rust_wasmi/Cargo.toml -- /tmp/plugin.wasm

# Or run the full automated parity check (JS == Rust wasmi byte-for-byte):
sh examples/wasm_plugin/run_e2e.sh --require-wasmi out/pionc2
```
