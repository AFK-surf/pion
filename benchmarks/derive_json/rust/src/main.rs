//! serde_json side of scripts/bench-derive-json.sh (same data and checksum as ../pion).
use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize)]
struct Item {
    id: i64,
    name: String,
    tags: Vec<String>,
    qty: i32,
    note: Option<String>,
    score: f64,
}

fn items(n: i64) -> Vec<Item> {
    (0..n)
        .map(|i| Item {
            id: i * 7919,
            name: format!("item-{}", i),
            tags: vec!["red".into(), format!("t{}", i % 13), "x".into()],
            qty: (i % 100) as i32,
            note: if i % 2 == 0 { Some(format!("note \"{}\"", i)) } else { None },
            score: i as f64 * 0.5 + 0.25,
        })
        .collect()
}

fn fnv(s: &str) -> i64 {
    let mut h: i64 = -3750763034362895579;
    for b in s.bytes() {
        h = (h ^ b as i64).wrapping_mul(1099511628211);
    }
    h
}

fn main() {
    let mode = std::env::args().nth(1).unwrap_or_else(|| "encode".into());
    let data = items(20000);
    if mode == "encode" {
        let mut total = 0i64;
        let mut last = String::new();
        for _ in 0..50 {
            last = serde_json::to_string(&data).unwrap();
            total += last.len() as i64;
        }
        println!("bytes={} fnv={}", total, fnv(&last));
    } else if mode == "decode" {
        let text = serde_json::to_string(&data).unwrap();
        let mut sum = 0i64;
        for _ in 0..50 {
            let back: Vec<Item> = serde_json::from_str(&text).unwrap();
            for it in back {
                sum += it.id + it.qty as i64 + it.name.len() as i64 + it.tags.len() as i64
                    + it.note.map(|s| s.len() as i64).unwrap_or(0) + (it.score * 4.0) as i64;
            }
        }
        println!("sum={}", sum);
    } else {
        let xs: Vec<f64> = (0..200000).map(|i| i as f64 * 1.37 + 0.001).collect();
        let mut acc = 0i64;
        for _ in 0..10 {
            let text = serde_json::to_string(&xs).unwrap();
            let back: Vec<f64> = serde_json::from_str(&text).unwrap();
            acc += text.len() as i64;
            for d in back {
                acc ^= d.to_bits() as i64;
            }
        }
        println!("acc={}", acc);
    }
}
