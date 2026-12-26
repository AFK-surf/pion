// Retain and call through the same Pion export as csrc/keep.c.
import fs from "node:fs";
import { pathToFileURL } from "node:url";

const { createPionRuntime } = await import(pathToFileURL(process.argv[2]).href);
const wasmBytes = fs.readFileSync(process.argv[3]);
const rt = createPionRuntime({ wasmBytes });
let wasm, saved;
const env = {
  ...rt.imports.env,
  take(id, f) {
    rt.imports.pion_rt.pion_rc_inc(f);
    saved = f;
  },
  later(x) {
    const result = wasm.invoke(saved, x);
    rt.imports.pion_rt.pion_rc_dec(saved);
    saved = undefined;
    return result;
  },
};
wasm = new WebAssembly.Instance(new WebAssembly.Module(wasmBytes), { ...rt.imports, env }).exports;
rt.bindExports(wasm);
wasm.main(0, 0n);
