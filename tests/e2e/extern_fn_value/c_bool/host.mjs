// The Wasm host of src/main.pion: the functions of csrc/c_bool.c, with the same garbage above
// the low 8 bits. Usage: node host.mjs <pion_wasm_rt.mjs> <c_bool.wasm>
import fs from "node:fs";
import { pathToFileURL } from "node:url";

const { createPionRuntime } = await import(pathToFileURL(process.argv[2]).href);
const wasmBytes = fs.readFileSync(process.argv[3]);
const rt = createPionRuntime({ wasmBytes });
const dirty = (i) => 0x5a5a5a00 | (i === 1 ? 1 : 0);
let wasm;
const env = {
  c_bool: (i) => i === 1,
  c_int: (i) => (i === 1 ? 1 : 0),
  c_dirty: dirty,
  c_call_export: (i) => wasm.pion_seen(dirty(i)),
  c_call_ptr: (f, i) => wasm.__indirect_function_table.get(Number(f))(dirty(i)),
};
const module = new WebAssembly.Module(wasmBytes);
wasm = new WebAssembly.Instance(module, { ...rt.imports, env: { ...rt.imports.env, ...env } }).exports;
rt.bindExports(wasm);
wasm.main(0, 0n);
