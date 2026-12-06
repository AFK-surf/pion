//! Reference native non-JIT Wasm32 plugin host using `wasmi` (iOS/W^X-safe interpreter).
//! Runs the exact `.wasm` emitted by:
//!   pionc build --release --target wasm32 --wasm-plugin examples/wasm_plugin/plugin -o plugin.wasm
//! with zero JS glue (`pion_wasm_rt*.mjs`), fuel metering, memory limits, bidirectional
//! `pion_plugin_alloc`/`pion_plugin_free` ownership, bounded host callbacks, and post-trap
//! re-entry verification.

use std::collections::BTreeMap;
use std::env;
use std::fmt::Write as _;
use std::fs;
use std::ops::Range;
use std::process;
use wasmi::core::TrapCode;
use wasmi::{Caller, Config, Engine, Error, Linker, Module, Store, StoreLimits, StoreLimitsBuilder};

const MAX_LOG_ENTRIES: usize = 64;
const MAX_LOG_BYTES: usize = 16 * 1024;
const MAX_KV_KEY_BYTES: usize = 4 * 1024;
const MAX_REENTRANCY_DEPTH: u32 = 1;

fn host_err(msg: impl Into<String>) -> Error {
    Error::new(msg)
}

fn checked_guest_ptr(ptr: i64) -> Result<usize, Error> {
    if ptr < 0 || ptr > u32::MAX as i64 {
        return Err(host_err(format!("guest pointer out of 32-bit range: {ptr}")));
    }
    Ok(ptr as usize)
}

fn checked_guest_range(mem_len: usize, ptr: i64, len: i32) -> Result<Range<usize>, Error> {
    let start = checked_guest_ptr(ptr)?;
    if len < 0 {
        return Err(host_err(format!("negative guest slice length: {len}")));
    }
    let n = len as usize;
    let end = start
        .checked_add(n)
        .ok_or_else(|| host_err("guest slice range overflow"))?;
    if end > mem_len {
        return Err(host_err(format!(
            "guest slice {start}..{end} out of linear memory bounds ({mem_len})"
        )));
    }
    Ok(start..end)
}

fn read_guest_utf8<'a>(data: &'a [u8], ptr: i64, len: i32) -> Result<&'a str, Error> {
    let range = checked_guest_range(data.len(), ptr, len)?;
    std::str::from_utf8(&data[range])
        .map_err(|e| host_err(format!("invalid UTF-8 from guest: {e}")))
}

struct Fnv1a64(u64);

impl Fnv1a64 {
    const OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
    const PRIME: u64 = 0x0000_0100_0000_01b3;

    fn new() -> Self {
        Self(Self::OFFSET)
    }

    fn update(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.0 ^= b as u64;
            self.0 = self.0.wrapping_mul(Self::PRIME);
        }
    }

    fn update_len_prefixed(&mut self, bytes: &[u8]) {
        self.update(&(bytes.len() as u32).to_le_bytes());
        self.update(bytes);
    }

    fn hex(&self) -> String {
        format!("{:016x}", self.0)
    }
}

struct HostState {
    limits: StoreLimits,
    kv: BTreeMap<String, String>,
    logs: Vec<String>,
    log_bytes: usize,
    reentrancy_depth: u32,
}

impl HostState {
    fn push_log(&mut self, msg: &str) -> Result<(), Error> {
        if self.logs.len() >= MAX_LOG_ENTRIES {
            return Err(host_err(format!(
                "host log entry limit exceeded ({MAX_LOG_ENTRIES})"
            )));
        }
        let next_bytes = self
            .log_bytes
            .checked_add(msg.len())
            .ok_or_else(|| host_err("host log byte counter overflow"))?;
        if next_bytes > MAX_LOG_BYTES {
            return Err(host_err(format!(
                "host log byte limit exceeded ({next_bytes} > {MAX_LOG_BYTES})"
            )));
        }
        self.log_bytes = next_bytes;
        self.logs.push(msg.to_string());
        Ok(())
    }
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{0008}' => out.push_str("\\b"),
            '\u{000C}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let _ = write!(&mut out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn read_response_slice<'a>(data: &'a [u8], out_ptr: i64) -> Result<&'a str, Error> {
    if out_ptr <= 0 {
        return Err(host_err(format!("invalid response pointer: {out_ptr}")));
    }
    let len_range = checked_guest_range(data.len(), out_ptr, 4)?;
    let out_len = i32::from_le_bytes([
        data[len_range.start],
        data[len_range.start + 1],
        data[len_range.start + 2],
        data[len_range.start + 3],
    ]);
    let payload_ptr = out_ptr
        .checked_add(4)
        .ok_or_else(|| host_err("response payload pointer overflow"))?;
    read_guest_utf8(data, payload_ptr, out_len)
}

fn main() {
    let wasm_path = match env::args().nth(1) {
        Some(p) => p,
        None => {
            eprintln!("usage: pion_wasm_plugin_wasmi_host <plugin.wasm>");
            process::exit(2);
        }
    };

    let bytes = fs::read(&wasm_path).unwrap_or_else(|e| {
        eprintln!("FAIL [wasmi-host]: read {wasm_path}: {e}");
        process::exit(1);
    });

    // Pure interpreter engine with deterministic fuel metering (zero JIT / W^X-safe for iOS).
    let mut config = Config::default();
    config.consume_fuel(true);
    config.wasm_simd(true);
    let engine = Engine::new(&config);

    let module = Module::new(&engine, &bytes).unwrap_or_else(|e| {
        eprintln!("FAIL [wasmi-host]: module compile: {e}");
        process::exit(1);
    });

    // 1. Verify zero pion_rt.* imports
    let mut imps: Vec<String> = module
        .imports()
        .map(|imp| format!("{}.{}", imp.module(), imp.name()))
        .collect();
    imps.sort();
    assert_eq!(
        imps,
        vec!["host.kv_get".to_string(), "host.log".to_string()],
        "unexpected imports: {imps:?}"
    );

    let mut kv = BTreeMap::new();
    kv.insert("mode".to_string(), "sandbox".to_string());
    kv.insert("\u{FEFF}mode".to_string(), "bom-ok".to_string());
    let state = HostState {
        limits: StoreLimitsBuilder::new()
            .memory_size(4 * 1024 * 1024) // hard 4 MiB linear memory ceiling
            .build(),
        kv,
        logs: Vec::new(),
        log_bytes: 0,
        reentrancy_depth: 0,
    };
    let mut store = Store::new(&engine, state);
    store.limiter(|s| &mut s.limits);
    store.set_fuel(200_000_000).expect("set_fuel");

    let mut linker = <Linker<HostState>>::new(&engine);

    linker
        .func_wrap(
            "host",
            "log",
            |mut caller: Caller<'_, HostState>, ptr: i64, len: i32| -> Result<(), Error> {
                let mem = caller
                    .get_export("memory")
                    .and_then(|e| e.into_memory())
                    .ok_or_else(|| host_err("missing exported memory"))?;
                let range = checked_guest_range(mem.data(&caller).len(), ptr, len)?;
                let st = caller.data();
                if st.logs.len() >= MAX_LOG_ENTRIES {
                    return Err(host_err(format!(
                        "host log entry limit exceeded ({MAX_LOG_ENTRIES})"
                    )));
                }
                let next_bytes = st
                    .log_bytes
                    .checked_add(range.len())
                    .ok_or_else(|| host_err("host log byte counter overflow"))?;
                if next_bytes > MAX_LOG_BYTES {
                    return Err(host_err(format!(
                        "host log byte limit exceeded ({next_bytes} > {MAX_LOG_BYTES})"
                    )));
                }
                let msg = read_guest_utf8(mem.data(&caller), ptr, len)?.to_string();
                caller.data_mut().push_log(&msg)
            },
        )
        .expect("define host.log");

    linker
        .func_wrap(
            "host",
            "kv_get",
            |mut caller: Caller<'_, HostState>,
             key_ptr: i64,
             key_len: i32,
             out_len_ptr: i64|
             -> Result<i64, Error> {
                let mem = caller
                    .get_export("memory")
                    .and_then(|e| e.into_memory())
                    .ok_or_else(|| host_err("missing exported memory"))?;
                let (key, olp) = {
                    let data = mem.data(&caller);
                    let key_range = checked_guest_range(data.len(), key_ptr, key_len)?;
                    if key_range.len() > MAX_KV_KEY_BYTES {
                        return Err(host_err(format!(
                            "kv key length exceeds limit ({} > {MAX_KV_KEY_BYTES})",
                            key_range.len()
                        )));
                    }
                    let key = std::str::from_utf8(&data[key_range])
                        .map_err(|e| host_err(format!("invalid UTF-8 kv key: {e}")))?
                        .to_string();
                    let olp_range = checked_guest_range(data.len(), out_len_ptr, 4)?;
                    (key, olp_range.start)
                };
                let val_opt = caller.data().kv.get(&key).cloned();
                let Some(val) = val_opt else {
                    mem.write(&mut caller, olp, &0i32.to_le_bytes())
                        .map_err(|e| host_err(format!("write kv miss len: {e}")))?;
                    return Ok(0);
                };
                if caller.data().reentrancy_depth >= MAX_REENTRANCY_DEPTH {
                    return Err(host_err("host.kv_get re-entrancy depth limit exceeded"));
                }
                // Bidirectional ownership: host calls guest's pion_plugin_alloc to place bytes in guest memory.
                let alloc_fn = caller
                    .get_export("pion_plugin_alloc")
                    .and_then(|e| e.into_func())
                    .ok_or_else(|| host_err("missing pion_plugin_alloc"))?
                    .typed::<i32, i32>(&caller)
                    .map_err(|e| host_err(format!("invalid pion_plugin_alloc signature: {e}")))?;
                let vb = val.as_bytes();
                let vb_len = i32::try_from(vb.len())
                    .map_err(|_| host_err("kv value length exceeds i32::MAX"))?;

                caller.data_mut().reentrancy_depth += 1;
                let alloc_res = alloc_fn.call(&mut caller, vb_len);
                caller.data_mut().reentrancy_depth -= 1;
                let dst = alloc_res?;
                if dst <= 0 {
                    return Err(host_err(format!(
                        "pion_plugin_alloc returned non-positive pointer: {dst}"
                    )));
                }
                let (dst_start, olp_start) = {
                    let data = mem.data(&caller);
                    let dst_range = checked_guest_range(data.len(), dst as i64, vb_len)?;
                    let olp_range = checked_guest_range(data.len(), out_len_ptr, 4)?;
                    (dst_range.start, olp_range.start)
                };
                mem.write(&mut caller, dst_start, vb)
                    .map_err(|e| host_err(format!("write kv value: {e}")))?;
                mem.write(&mut caller, olp_start, &vb_len.to_le_bytes())
                    .map_err(|e| host_err(format!("write kv len: {e}")))?;
                Ok((dst as u32) as i64)
            },
        )
        .expect("define host.kv_get");

    let instance = linker
        .instantiate(&mut store, &module)
        .expect("instantiate")
        .start(&mut store)
        .expect("start (__pion_wasm_start)");

    let memory = instance.get_memory(&store, "memory").expect("memory export");
    let p_alloc = instance
        .get_typed_func::<i32, i32>(&store, "pion_plugin_alloc")
        .expect("pion_plugin_alloc");
    let p_free = instance
        .get_typed_func::<i32, ()>(&store, "pion_plugin_free")
        .expect("pion_plugin_free");
    let process_req = instance
        .get_typed_func::<(i64, i32), i64>(&store, "process_request")
        .expect("process_request");
    let trigger_oob = instance
        .get_typed_func::<i32, i32>(&store, "trigger_oob")
        .expect("trigger_oob");
    let trigger_panic = instance
        .get_typed_func::<(), i32>(&store, "trigger_panic")
        .expect("trigger_panic");
    let spin_sum = instance
        .get_typed_func::<i32, i32>(&store, "spin_sum")
        .expect("spin_sum");

    // 2. Allocator contract edge cases + StoreLimits memory-cap OOM trap
    assert_eq!(p_alloc.call(&mut store, 0).expect("alloc(0)"), 0);
    assert_eq!(p_alloc.call(&mut store, -32).expect("alloc(-32)"), 0);
    p_free.call(&mut store, 0).expect("free(0)");
    let overflow_err = p_alloc
        .call(&mut store, 0x7fff_fff0)
        .expect_err("alloc(0x7ffffff0) must trap");
    assert_eq!(
        overflow_err.as_trap_code(),
        Some(TrapCode::UnreachableCodeReached),
        "unexpected trap for alloc(0x7ffffff0): {overflow_err:?}"
    );
    // Requesting > 4 MiB must hit StoreLimits (memory.grow == -1) and trap cleanly without corrupting heap.
    let oom_err = p_alloc
        .call(&mut store, 5 * 1024 * 1024)
        .expect_err("alloc(5 MiB) must hit StoreLimits and trap");
    assert_eq!(
        oom_err.as_trap_code(),
        Some(TrapCode::UnreachableCodeReached),
        "unexpected trap for alloc(5 MiB): {oom_err:?}"
    );

    // 3. 1,000-round request/response loop + full-response digest + strict 0 B steady-state growth
    let mem_start = memory.data_size(&store);
    let mut first_resp = String::new();
    let mut last_resp = String::new();
    let mut digest = Fnv1a64::new();
    for i in 0..1000 {
        let payload = format!("item:payload-{i}");
        let pb = payload.as_bytes();
        let in_ptr = p_alloc.call(&mut store, pb.len() as i32).expect("alloc in");
        assert!(in_ptr > 0 && (in_ptr & 7) == 0, "bad in_ptr={in_ptr}");
        memory
            .write(&mut store, (in_ptr as u32) as usize, pb)
            .expect("write payload");
        let out_ptr = process_req
            .call(&mut store, ((in_ptr as u32) as i64, pb.len() as i32))
            .expect("process_request");
        {
            let data = memory.data(&store);
            let resp = read_response_slice(data, out_ptr).expect("validated response slice");
            digest.update_len_prefixed(resp.as_bytes());
            if i == 0 {
                first_resp = resp.to_string();
            } else if i == 999 {
                last_resp = resp.to_string();
            }
        }
        p_free
            .call(&mut store, (out_ptr as u32) as i32)
            .expect("free out");
    }
    let mem_end = memory.data_size(&store);
    assert_eq!(
        mem_end, mem_start,
        "linear memory grew during 1,000-round loop: {mem_start} -> {mem_end}"
    );

    // 4. OOB & panic traps + post-trap re-entry
    assert_eq!(trigger_oob.call(&mut store, 1).expect("oob(1)"), 20);
    let oob_err = trigger_oob
        .call(&mut store, 9)
        .expect_err("oob(9) must trap");
    assert_eq!(
        oob_err.as_trap_code(),
        Some(TrapCode::UnreachableCodeReached),
        "unexpected trap for oob(9): {oob_err:?}"
    );
    let oob_reentry = trigger_oob.call(&mut store, 2).expect("post-OOB re-entry");
    assert_eq!(oob_reentry, 30);

    let panic_err = trigger_panic
        .call(&mut store, ())
        .expect_err("panic must trap");
    assert_eq!(
        panic_err.as_trap_code(),
        Some(TrapCode::UnreachableCodeReached),
        "unexpected trap for panic: {panic_err:?}"
    );
    let spin16 = spin_sum.call(&mut store, 16).expect("spin_sum(16)");
    assert_eq!(spin16, 56);

    // 5. Fuel metering verification: tight fuel budget halts deterministically with OutOfFuel,
    //    and refilling fuel lets the same export complete cleanly.
    store.set_fuel(500).expect("set tiny fuel");
    let fuel_err = spin_sum
        .call(&mut store, 100_000)
        .expect_err("spin_sum(100000) must exhaust fuel");
    assert_eq!(
        fuel_err.as_trap_code(),
        Some(TrapCode::OutOfFuel),
        "expected OutOfFuel trap, got: {fuel_err:?}"
    );
    store.set_fuel(1_000_000).expect("refill fuel");
    let spin16_after_fuel = spin_sum
        .call(&mut store, 16)
        .expect("spin_sum(16) after fuel refill");
    assert_eq!(spin16_after_fuel, 56);

    let resp_digest = digest.hex();
    let imps_json = imps
        .iter()
        .map(|s| json_escape(s))
        .collect::<Vec<_>>()
        .join(",");
    let logs_json = store
        .data()
        .logs
        .iter()
        .map(|s| json_escape(s))
        .collect::<Vec<_>>()
        .join(",");
    println!(
        "{{\"imports\":[{imps_json}],\"first\":{},\"last\":{},\"resp_digest\":{},\"logs\":[{logs_json}],\"oob_reentry\":{oob_reentry},\"spin16\":{spin16},\"mem_growth_bytes\":{}}}",
        json_escape(&first_resp),
        json_escape(&last_resp),
        json_escape(&resp_digest),
        mem_end - mem_start
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn checked_guest_bounds_reject_malformed_pointers_and_lengths() {
        assert!(checked_guest_ptr(-1).is_err());
        assert!(checked_guest_ptr((u32::MAX as i64) + 1).is_err());
        assert_eq!(checked_guest_ptr(16).unwrap(), 16);

        assert!(checked_guest_range(64, 0, -1).is_err());
        assert!(checked_guest_range(64, 60, 5).is_err());
        assert!(checked_guest_range(64, 0x1_0000_0000, 4).is_err());
        assert_eq!(checked_guest_range(64, 12, 8).unwrap(), 12..20);
    }

    #[test]
    fn read_response_slice_validates_before_allocating() {
        let mut mem = vec![0u8; 32];
        // Negative out_len (-1) must return Err, never cast to huge usize.
        mem[8..12].copy_from_slice(&(-1i32).to_le_bytes());
        assert!(read_response_slice(&mem, 8).is_err());

        // Huge out_len (1000) exceeding linear memory must return Err without allocating.
        mem[8..12].copy_from_slice(&(1000i32).to_le_bytes());
        assert!(read_response_slice(&mem, 8).is_err());

        // Invalid UTF-8 inside valid range must return Err.
        mem[8..12].copy_from_slice(&(2i32).to_le_bytes());
        mem[12..14].copy_from_slice(&[0xff, 0xfe]);
        assert!(read_response_slice(&mem, 8).is_err());

        // Valid response returns slice cleanly.
        mem[8..12].copy_from_slice(&(2i32).to_le_bytes());
        mem[12..14].copy_from_slice(b"ok");
        assert_eq!(read_response_slice(&mem, 8).unwrap(), "ok");
    }

    #[test]
    fn host_log_limits_cap_entries_and_bytes() {
        let mut st = HostState {
            limits: StoreLimitsBuilder::new().build(),
            kv: BTreeMap::new(),
            logs: Vec::new(),
            log_bytes: 0,
            reentrancy_depth: 0,
        };
        for _ in 0..MAX_LOG_ENTRIES {
            st.push_log("x").unwrap();
        }
        assert!(st.push_log("overflow-entry").is_err());

        let mut st2 = HostState {
            limits: StoreLimitsBuilder::new().build(),
            kv: BTreeMap::new(),
            logs: Vec::new(),
            log_bytes: 0,
            reentrancy_depth: 0,
        };
        let big = "a".repeat(MAX_LOG_BYTES);
        st2.push_log(&big).unwrap();
        assert!(st2.push_log("b").is_err());
    }

    #[test]
    fn json_escape_matches_js_control_char_encoding_and_preserves_bom() {
        assert_eq!(
            json_escape("\u{0000}\u{0008}\u{000C}\n\r\t\u{001F}\"\\"),
            "\"\\u0000\\b\\f\\n\\r\\t\\u001f\\\"\\\\\""
        );
        let bom_bytes = "\u{FEFF}mode".as_bytes();
        let decoded = read_guest_utf8(bom_bytes, 0, bom_bytes.len() as i32).unwrap();
        assert_eq!(decoded, "\u{FEFF}mode");
        assert_ne!(decoded, "mode");
    }
}
