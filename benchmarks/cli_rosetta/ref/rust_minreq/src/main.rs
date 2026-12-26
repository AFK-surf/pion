fn main() { let r = minreq::get("https://example.com/").send().unwrap(); println!("hello {}", r.status_code); }
