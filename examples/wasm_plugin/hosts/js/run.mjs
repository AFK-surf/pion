// Reference zero-JS-glue Node.js host (standard WebAssembly.Instance API, ZERO pion_wasm_rt*.mjs).
// Usage: node examples/wasm_plugin/hosts/js/run.mjs <path/to/plugin.wasm>

import fs from "node:fs";
import crypto from "node:crypto";

const wasmPath = process.argv[2];
if (!wasmPath) {
  console.error("usage: node run.mjs <plugin.wasm>");
  process.exit(2);
}

const MAX_LOG_ENTRIES = 64;
const MAX_LOG_BYTES = 16 * 1024;
const MAX_KV_KEY_BYTES = 4 * 1024;
const MAX_REENTRANCY_DEPTH = 1;
const FNV_OFFSET = 0xcbf29ce484222325n;
const FNV_PRIME = 0x100000001b3n;
const U64_MASK = 0xffffffffffffffffn;

function assert(cond, msg) {
  if (!cond) {
    console.error("FAIL [js-host]:", msg);
    process.exit(1);
  }
}

function checkedGuestPtr(ptr) {
  const n = typeof ptr === "bigint" ? ptr : BigInt(ptr);
  if (n < 0n || n > 0xffffffffn) {
    throw new RangeError(`guest pointer out of 32-bit range: ${n}`);
  }
  return Number(n);
}

function checkedGuestRange(bufLen, ptr, len) {
  const start = checkedGuestPtr(ptr);
  if (!Number.isInteger(len) || len < 0) {
    throw new RangeError(`invalid guest slice length: ${len}`);
  }
  const end = start + len;
  if (end > bufLen) {
    throw new RangeError(`guest slice ${start}..${end} out of linear memory bounds (${bufLen})`);
  }
  return { start, end };
}

function fnv1aUpdate(h, bytes) {
  for (let i = 0; i < bytes.length; i++) {
    h = ((h ^ BigInt(bytes[i])) * FNV_PRIME) & U64_MASK;
  }
  return h;
}

function fnv1aUpdateLenPrefixed(h, bytes) {
  const lenBuf = new Uint8Array(4);
  new DataView(lenBuf.buffer).setUint32(0, bytes.length, true);
  h = fnv1aUpdate(h, lenBuf);
  return fnv1aUpdate(h, bytes);
}

function expectWasmTrap(fn, label) {
  let caught = null;
  try {
    fn();
  } catch (err) {
    caught = err;
  }
  assert(
    caught instanceof WebAssembly.RuntimeError,
    `${label}: expected WebAssembly.RuntimeError, got ${caught ? caught.constructor?.name + ": " + caught.message : "no error"}`,
  );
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
let logBytes = 0;
let reentrancyDepth = 0;
const hostKv = new Map([
  ["mode", "sandbox"],
  ["\uFEFFmode", "bom-ok"],
]);
const utf8Decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
let exportsRef = null;

const inst = new WebAssembly.Instance(mod, {
  host: {
    log(ptr, len) {
      const buf = exportsRef.memory.buffer;
      const { start } = checkedGuestRange(buf.byteLength, ptr, len);
      if (logs.length >= MAX_LOG_ENTRIES) {
        throw new Error(`host log entry limit exceeded (${MAX_LOG_ENTRIES})`);
      }
      if (logBytes + len > MAX_LOG_BYTES) {
        throw new Error(`host log byte limit exceeded (${logBytes + len} > ${MAX_LOG_BYTES})`);
      }
      const msg = utf8Decoder.decode(new Uint8Array(buf, start, len));
      logBytes += len;
      logs.push(msg);
    },
    kv_get(keyPtr, keyLen, outLenPtr) {
      const buf = exportsRef.memory.buffer;
      const { start: kp } = checkedGuestRange(buf.byteLength, keyPtr, keyLen);
      if (keyLen > MAX_KV_KEY_BYTES) {
        throw new Error(`kv key length exceeds limit (${keyLen} > ${MAX_KV_KEY_BYTES})`);
      }
      const { start: olp } = checkedGuestRange(buf.byteLength, outLenPtr, 4);
      const key = utf8Decoder.decode(new Uint8Array(buf, kp, keyLen));
      const val = hostKv.get(key);
      if (val === undefined) {
        new DataView(buf).setInt32(olp, 0, true);
        return 0n;
      }
      if (reentrancyDepth >= MAX_REENTRANCY_DEPTH) {
        throw new Error("host.kv_get re-entrancy depth limit exceeded");
      }
      const vb = Buffer.from(val, "utf8");
      // Bidirectional ownership: host allocates directly in guest linear memory via pion_plugin_alloc.
      reentrancyDepth += 1;
      let dst;
      try {
        dst = exportsRef.pion_plugin_alloc(vb.length);
      } finally {
        reentrancyDepth -= 1;
      }
      if (dst <= 0) {
        throw new Error(`pion_plugin_alloc returned non-positive pointer: ${dst}`);
      }
      const curBuf = exportsRef.memory.buffer;
      const { start: dstStart } = checkedGuestRange(curBuf.byteLength, dst, vb.length);
      const { start: curOlp } = checkedGuestRange(curBuf.byteLength, outLenPtr, 4);
      new Uint8Array(curBuf, dstStart, vb.length).set(vb);
      new DataView(curBuf).setInt32(curOlp, vb.length, true);
      return BigInt(dst >>> 0);
    },
  },
});
exportsRef = inst.exports;

// 2. Allocator contract edge cases
assert(exportsRef.pion_plugin_alloc(0) === 0, "alloc(0) != 0");
assert(exportsRef.pion_plugin_alloc(-32) === 0, "alloc(-32) != 0");
exportsRef.pion_plugin_free(0);
expectWasmTrap(() => exportsRef.pion_plugin_alloc(0x7ffffff0), "alloc(0x7ffffff0)");

// 3. 1,000-round request/response loop + full-response digest + strict 0 B steady-state growth
const memStart = exportsRef.memory.buffer.byteLength;
let firstResp = "";
let lastResp = "";
let respDigest = FNV_OFFSET;
for (let i = 0; i < 1000; i++) {
  const payload = Buffer.from(`item:payload-${i}`, "utf8");
  const inPtr = exportsRef.pion_plugin_alloc(payload.length);
  assert(inPtr > 0 && (inPtr & 7) === 0, `bad inPtr=${inPtr}`);
  new Uint8Array(exportsRef.memory.buffer, inPtr, payload.length).set(payload);
  const outPtr = exportsRef.process_request(BigInt(inPtr >>> 0), payload.length);
  assert(outPtr > 0n, "process_request returned non-positive pointer");
  const curBuf = exportsRef.memory.buffer;
  const { start: op } = checkedGuestRange(curBuf.byteLength, outPtr, 4);
  const outLen = new DataView(curBuf).getInt32(op, true);
  const { start: rp } = checkedGuestRange(curBuf.byteLength, outPtr + 4n, outLen);
  const respBytes = new Uint8Array(curBuf, rp, outLen);
  const resp = utf8Decoder.decode(respBytes);
  respDigest = fnv1aUpdateLenPrefixed(respDigest, respBytes);
  exportsRef.pion_plugin_free(op);
  if (i === 0) firstResp = resp;
  if (i === 999) lastResp = resp;
}
const memEnd = exportsRef.memory.buffer.byteLength;
assert(memEnd === memStart, `linear memory grew during 1,000-round loop: ${memStart} -> ${memEnd}`);

const wantFirstSummary = "pion-plugin-v3|sandbox|1|item|payload-0|dot=20";
const wantFirstDig = crypto.createHash("sha256").update(wantFirstSummary).digest("hex").slice(0, 12);
const wantLastSummary = "pion-plugin-v3|sandbox|1000|item|payload-999|dot=20";
const wantLastDig = crypto.createHash("sha256").update(wantLastSummary).digest("hex").slice(0, 12);
assert(firstResp === `${wantFirstSummary}|sha=${wantFirstDig}`, `first mismatch: ${firstResp}`);
assert(lastResp === `${wantLastSummary}|sha=${wantLastDig}`, `last mismatch: ${lastResp}`);
assert(
  logs.length === 2 && logs[0] === `req#1:${wantFirstDig}:bom-ok` && logs[1] === `req#1000:${wantLastDig}`,
  `logs mismatch: ${JSON.stringify(logs)}`,
);

// 4. Trap + post-trap re-entry (strict WebAssembly.RuntimeError check)
assert(exportsRef.trigger_oob(1) === 20, "trigger_oob(1) != 20");
expectWasmTrap(() => exportsRef.trigger_oob(9), "trigger_oob(9)");
assert(exportsRef.trigger_oob(2) === 30, "post-OOB re-entry failed");

expectWasmTrap(() => exportsRef.trigger_panic(), "trigger_panic()");
assert(exportsRef.spin_sum(16) === 56, "spin_sum(16) != 56");

console.log(
  JSON.stringify({
    imports: imps,
    first: firstResp,
    last: lastResp,
    resp_digest: respDigest.toString(16).padStart(16, "0"),
    logs,
    oob_reentry: exportsRef.trigger_oob(2),
    spin16: exportsRef.spin_sum(16),
    mem_growth_bytes: memEnd - memStart,
  }),
);
