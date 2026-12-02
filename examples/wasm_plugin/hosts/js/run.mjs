// Reference zero-JS-glue host (Browser / Node standard WebAssembly API, ZERO pion_wasm_rt*.mjs).
// Usage: node examples/wasm_plugin/hosts/js/run.mjs <path/to/plugin.wasm>

import fs from "node:fs";
import crypto from "node:crypto";

const wasmPath = process.argv[2];
if (!wasmPath) {
  console.error("usage: node run.mjs <plugin.wasm>");
  process.exit(2);
}

function assert(cond, msg) {
  if (!cond) {
    console.error("FAIL [js-host]:", msg);
    process.exit(1);
  }
}

const bytes = fs.readFileSync(wasmPath);
assert(WebAssembly.validate(bytes), "plugin.wasm failed WebAssembly.validate()");
const mod = new WebAssembly.Module(bytes);

// 1. Verify zero pion_rt.* imports
const imps = WebAssembly.Module.imports(mod).map((x) => `${x.module}.${x.name}`).sort();
assert(
  JSON.stringify(imps) === JSON.stringify(["host.kv_get", "host.log"]),
  `unexpected imports: ${JSON.stringify(imps)}`,
);

const logs = [];
const hostKv = new Map([["mode", "sandbox"]]);
let exportsRef = null;

const inst = new WebAssembly.Instance(mod, {
  host: {
    log(ptr, len) {
      const p = Number(ptr);
      const u8 = new Uint8Array(exportsRef.memory.buffer, p, len | 0);
      logs.push(Buffer.from(u8).toString("utf8"));
    },
    kv_get(keyPtr, keyLen, outLenPtr) {
      const kp = Number(keyPtr);
      const olp = Number(outLenPtr);
      const key = Buffer.from(new Uint8Array(exportsRef.memory.buffer, kp, keyLen | 0)).toString("utf8");
      const val = hostKv.get(key);
      if (val === undefined) {
        new DataView(exportsRef.memory.buffer).setInt32(olp, 0, true);
        return 0n;
      }
      const vb = Buffer.from(val, "utf8");
      // Bidirectional ownership: host allocates directly in guest linear memory via pion_plugin_alloc.
      const dst = exportsRef.pion_plugin_alloc(vb.length);
      assert(dst > 0, "pion_plugin_alloc returned 0 inside host.kv_get");
      new Uint8Array(exportsRef.memory.buffer, dst, vb.length).set(vb);
      new DataView(exportsRef.memory.buffer).setInt32(olp, vb.length, true);
      return BigInt(dst >>> 0);
    },
  },
});
exportsRef = inst.exports;

// 2. Allocator contract edge cases
assert(exportsRef.pion_plugin_alloc(0) === 0, "alloc(0) != 0");
assert(exportsRef.pion_plugin_alloc(-32) === 0, "alloc(-32) != 0");
exportsRef.pion_plugin_free(0);
let overflowTrapped = false;
try {
  exportsRef.pion_plugin_alloc(0x7ffffff0);
} catch (_) {
  overflowTrapped = true;
}
assert(overflowTrapped, "alloc(0x7ffffff0) must trap");

// 3. 1,000-round request/response loop + zero linear memory leak
const memStart = exportsRef.memory.buffer.byteLength;
let firstResp = "";
let lastResp = "";
for (let i = 0; i < 1000; i++) {
  const payload = Buffer.from(`item:payload-${i}`, "utf8");
  const inPtr = exportsRef.pion_plugin_alloc(payload.length);
  assert(inPtr > 0 && (inPtr & 7) === 0, `bad inPtr=${inPtr}`);
  new Uint8Array(exportsRef.memory.buffer, inPtr, payload.length).set(payload);
  const outPtr = Number(exportsRef.process_request(BigInt(inPtr >>> 0), payload.length));
  assert(outPtr > 0, "process_request returned 0");
  const dv = new DataView(exportsRef.memory.buffer);
  const outLen = dv.getInt32(outPtr, true);
  const resp = Buffer.from(new Uint8Array(exportsRef.memory.buffer, outPtr + 4, outLen)).toString("utf8");
  exportsRef.pion_plugin_free(outPtr);
  if (i === 0) firstResp = resp;
  if (i === 999) lastResp = resp;
}
const memEnd = exportsRef.memory.buffer.byteLength;
assert(memEnd - memStart <= 256 * 1024, `memory leaked: ${memStart} -> ${memEnd}`);

const wantFirstSummary = "pion-plugin-v3|sandbox|1|item|payload-0|dot=20";
const wantFirstDig = crypto.createHash("sha256").update(wantFirstSummary).digest("hex").slice(0, 12);
const wantLastSummary = "pion-plugin-v3|sandbox|1000|item|payload-999|dot=20";
const wantLastDig = crypto.createHash("sha256").update(wantLastSummary).digest("hex").slice(0, 12);
assert(firstResp === `${wantFirstSummary}|sha=${wantFirstDig}`, `first mismatch: ${firstResp}`);
assert(lastResp === `${wantLastSummary}|sha=${wantLastDig}`, `last mismatch: ${lastResp}`);
assert(logs.length === 2 && logs[0] === `req#1:${wantFirstDig}` && logs[1] === `req#1000:${wantLastDig}`, `logs mismatch: ${JSON.stringify(logs)}`);

// 4. Trap + post-trap re-entry
assert(exportsRef.trigger_oob(1) === 20, "trigger_oob(1) != 20");
let oobTrapped = false;
try { exportsRef.trigger_oob(9); } catch (_) { oobTrapped = true; }
assert(oobTrapped, "trigger_oob(9) must trap");
assert(exportsRef.trigger_oob(2) === 30, "post-OOB re-entry failed");

let panicTrapped = false;
try { exportsRef.trigger_panic(); } catch (_) { panicTrapped = true; }
assert(panicTrapped, "trigger_panic must trap");
assert(exportsRef.spin_sum(16) === 56, "spin_sum(16) != 56");

console.log(
  JSON.stringify({
    imports: imps,
    first: firstResp,
    last: lastResp,
    logs,
    oob_reentry: exportsRef.trigger_oob(2),
    spin16: exportsRef.spin_sum(16),
    mem_growth_bytes: memEnd - memStart,
  }),
);
