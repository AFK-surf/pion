//! Reference native non-JIT Wasm32 plugin host using `wasmi` (iOS/W^X-safe interpreter).
//! Runs the exact `.wasm` emitted by:
//!   pionc build --release --target wasm32 --wasm-plugin examples/wasm_plugin/plugin -o plugin.wasm
//! with zero JS glue (`pion_wasm_rt*.mjs`), fuel metering, memory limits, bidirectional
//! `pion_plugin_alloc`/`pion_plugin_free` ownership, and post-trap re-entry verification.

use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::process;
use wasmi::{Caller, Config, Engine, Linker, Module, Store, StoreLimits, StoreLimitsBuilder};

struct HostState {
    limits: StoreLimits,
    kv: BTreeMap<String, String>,
    logs: Vec<String>,
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out.push('"');
    out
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
    let state = HostState {
        limits: StoreLimitsBuilder::new()
            .memory_size(4 * 1024 * 1024) // hard 4 MiB linear memory ceiling
            .build(),
        kv,
        logs: Vec::new(),
    };
    let mut store = Store::new(&engine, state);
    store.limiter(|s| &mut s.limits);
    store.set_fuel(200_000_000).expect("set_fuel");

    let mut linker = <Linker<HostState>>::new(&engine);

    linker
        .func_wrap("host", "log", |mut caller: Caller<'_, HostState>, ptr: i64, len: i32| {
            let mem = caller
                .get_export("memory")
                .and_then(|e| e.into_memory())
                .expect("missing exported memory");
            let p = (ptr as u32) as usize;
            let n = len.max(0) as usize;
            let data = mem.data(&caller);
            let msg = std::str::from_utf8(&data[p..p + n])
                .expect("invalid utf-8 in host.log")
                .to_string();
            caller.data_mut().logs.push(msg);
        })
        .expect("define host.log");

    linker
        .func_wrap(
            "host",
            "kv_get",
            |mut caller: Caller<'_, HostState>, key_ptr: i64, key_len: i32, out_len_ptr: i64| -> i64 {
                let mem = caller
                    .get_export("memory")
                    .and_then(|e| e.into_memory())
                    .expect("missing exported memory");
                let kp = (key_ptr as u32) as usize;
                let kn = key_len.max(0) as usize;
                let key = std::str::from_utf8(&mem.data(&caller)[kp..kp + kn])
                    .expect("invalid utf-8 key")
                    .to_string();
                let val_opt = caller.data().kv.get(&key).cloned();
                let olp = (out_len_ptr as u32) as usize;
                let Some(val) = val_opt else {
                    mem.write(&mut caller, olp, &0i32.to_le_bytes()).expect("write len=0");
                    return 0;
                };
                // Bidirectional ownership: host calls guest's pion_plugin_alloc to place bytes in guest memory.
                let alloc_fn = caller
                    .get_export("pion_plugin_alloc")
                    .and_then(|e| e.into_func())
                    .expect("missing pion_plugin_alloc")
                    .typed::<i32, i32>(&caller)
                    .expect("pion_plugin_alloc signature");
                let vb = val.as_bytes();
                let dst = alloc_fn
                    .call(&mut caller, vb.len() as i32)
                    .expect("pion_plugin_alloc inside host.kv_get");
                assert!(dst > 0, "pion_plugin_alloc returned 0 inside host.kv_get");
                mem.write(&mut caller, (dst as u32) as usize, vb)
                    .expect("write kv value");
                mem.write(&mut caller, olp, &(vb.len() as i32).to_le_bytes())
                    .expect("write kv len");
                (dst as u32) as i64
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
    assert!(
        p_alloc.call(&mut store, 0x7fff_fff0).is_err(),
        "alloc(0x7ffffff0) must trap"
    );
    // Requesting > 4 MiB must hit StoreLimits (memory.grow == -1) and trap cleanly without corrupting heap.
    assert!(
        p_alloc.call(&mut store, 5 * 1024 * 1024).is_err(),
        "alloc(5 MiB) must hit StoreLimits and trap"
    );

    // 3. 1,000-round request/response loop + zero linear memory leak
    let mem_start = memory.data_size(&store);
    let mut first_resp = String::new();
    let mut last_resp = String::new();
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
        assert!(out_ptr > 0, "process_request returned 0");
        let op = (out_ptr as u32) as usize;
        let mut len_buf = [0u8; 4];
        memory.read(&store, op, &mut len_buf).expect("read out_len");
        let out_len = i32::from_le_bytes(len_buf) as usize;
        let mut resp_buf = vec![0u8; out_len];
        memory
            .read(&store, op + 4, &mut resp_buf)
            .expect("read resp");
        let resp = String::from_utf8(resp_buf).expect("utf8 resp");
        p_free
            .call(&mut store, (out_ptr as u32) as i32)
            .expect("free out");
        if i == 0 {
            first_resp = resp;
        } else if i == 999 {
            last_resp = resp;
        }
    }
    let mem_end = memory.data_size(&store);
    assert!(
        mem_end - mem_start <= 256 * 1024,
        "memory leaked: {mem_start} -> {mem_end}"
    );

    // 4. OOB & panic traps + post-trap re-entry
    assert_eq!(trigger_oob.call(&mut store, 1).expect("oob(1)"), 20);
    assert!(trigger_oob.call(&mut store, 9).is_err(), "oob(9) must trap");
    let oob_reentry = trigger_oob.call(&mut store, 2).expect("post-OOB re-entry");
    assert_eq!(oob_reentry, 30);

    assert!(trigger_panic.call(&mut store, ()).is_err(), "panic must trap");
    let spin16 = spin_sum.call(&mut store, 16).expect("spin_sum(16)");
    assert_eq!(spin16, 56);

    // 5. Fuel metering verification: tight fuel budget halts long plugin loop deterministically
    store.set_fuel(500).expect("set tiny fuel");
    assert!(
        spin_sum.call(&mut store, 100_000).is_err(),
        "spin_sum(100000) must exhaust fuel"
    );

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
        "{{\"imports\":[{imps_json}],\"first\":{},\"last\":{},\"logs\":[{logs_json}],\"oob_reentry\":{oob_reentry},\"spin16\":{spin16},\"mem_growth_bytes\":{}}}",
        json_escape(&first_resp),
        json_escape(&last_resp),
        mem_end - mem_start
    );
}
