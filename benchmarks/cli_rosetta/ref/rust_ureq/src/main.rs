fn main() { let r = ureq::get("https://example.com/").call().unwrap(); println!("hello {}", r.status().as_u16()); }
