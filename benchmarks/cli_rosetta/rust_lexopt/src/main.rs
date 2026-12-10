//! relman-min (SPEC.md) the small way: lexopt, minreq (the system's TLS) and
//! a hand-written JSON for the flat config object.
use std::io::Write;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

const USAGE: &str = "usage: relman-min [--json] api <URL> [--token <TOKEN>] | download <URL> -o <FILE> | config <KEY> [<VALUE>] | run -- <COMMAND>...";

fn quote(s: &str) -> String {
    let mut o = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            '\r' => o.push_str("\\r"),
            '\t' => o.push_str("\\t"),
            c if (c as u32) < 0x20 => o.push_str(&format!("\\u{:04x}", c as u32)),
            c => o.push(c),
        }
    }
    o.push('"');
    o
}

/// The flat `{"key":"value",...}` object of the config file.
/// A JSON object whose values are strings, read whole (whitespace wherever
/// JSON allows it, every escape); `None` for anything else, so nothing this
/// program cannot write back is lost by a write.
fn parse_object(s: &str) -> Option<Vec<(String, String)>> {
    let b = s.as_bytes();
    let mut i = 0;
    let mut out = Vec::new();
    let ws = |i: &mut usize| {
        while *i < b.len() && matches!(b[*i], b' ' | b'\t' | b'\n' | b'\r') {
            *i += 1;
        }
    };
    let hex4 = |at: usize| -> Option<u32> { u32::from_str_radix(std::str::from_utf8(b.get(at..at + 4)?).ok()?, 16).ok() };
    let string = |i: &mut usize| -> Option<String> {
        if b.get(*i) != Some(&b'"') {
            return None;
        }
        *i += 1;
        let mut v = Vec::new();
        loop {
            let c = *b.get(*i)?;
            if c == b'"' {
                break;
            }
            if c < 0x20 {
                return None;
            }
            if c == b'\\' {
                *i += 1;
                match *b.get(*i)? {
                    b'"' => v.push(b'"'),
                    b'\\' => v.push(b'\\'),
                    b'/' => v.push(b'/'),
                    b'b' => v.push(8),
                    b'f' => v.push(12),
                    b'n' => v.push(b'\n'),
                    b't' => v.push(b'\t'),
                    b'r' => v.push(b'\r'),
                    b'u' => {
                        let mut cp = hex4(*i + 1)?;
                        *i += 4;
                        if (0xD800..0xDC00).contains(&cp) {
                            if b.get(*i + 1) != Some(&b'\\') || b.get(*i + 2) != Some(&b'u') {
                                return None;
                            }
                            let lo = hex4(*i + 3)?;
                            if !(0xDC00..0xE000).contains(&lo) {
                                return None;
                            }
                            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                            *i += 6;
                        }
                        let ch = char::from_u32(cp)?;
                        let mut buf = [0; 4];
                        v.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
                    }
                    _ => return None,
                }
            } else {
                v.push(c);
            }
            *i += 1;
        }
        *i += 1;
        String::from_utf8(v).ok()
    };
    ws(&mut i);
    if b.get(i) != Some(&b'{') {
        return None;
    }
    i += 1;
    ws(&mut i);
    if b.get(i) == Some(&b'}') {
        i += 1;
    } else {
        loop {
            let k = string(&mut i)?;
            ws(&mut i);
            if b.get(i) != Some(&b':') {
                return None;
            }
            i += 1;
            ws(&mut i);
            let v = string(&mut i)?;
            out.push((k, v));
            ws(&mut i);
            match b.get(i) {
                Some(b',') => {
                    i += 1;
                    ws(&mut i);
                }
                Some(b'}') => {
                    i += 1;
                    break;
                }
                _ => return None,
            }
        }
    }
    ws(&mut i);
    if i != b.len() {
        return None;
    }
    Some(out)
}

fn fail(json: bool, msg: &str) -> ExitCode {
    if json { eprintln!("{{\"error\":{}}}", quote(msg)); } else { eprintln!("relman-min: {msg}"); }
    ExitCode::from(1)
}

fn usage() -> ExitCode {
    eprintln!("{USAGE}");
    ExitCode::from(2)
}

fn api(json: bool, url: &str, token: Option<String>) -> ExitCode {
    let mut req = minreq::get(url);
    if let Some(t) = token { req = req.with_header("Authorization", format!("Bearer {t}")); }
    match req.send() {
        Ok(resp) => {
            let body = resp.as_str().unwrap_or("").to_string();
            let mut out = std::io::stdout().lock();
            if json {
                let _ = writeln!(out, "{{\"status\":{},\"body\":{}}}", resp.status_code, quote(&body));
            } else {
                let _ = out.write_all(body.as_bytes());
            }
            if (200..300).contains(&resp.status_code) { ExitCode::SUCCESS } else { ExitCode::from(1) }
        }
        Err(e) => fail(json, &e.to_string()),
    }
}

/// A new file beside `target`, created exclusively under a unique name
/// (`<target>.<pid>.<n><suffix>`), so no other file there is ever written.
fn create_beside(target: &std::path::Path, suffix: &str) -> std::io::Result<(std::fs::File, std::path::PathBuf)> {
    let name = target.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let dir = target.parent().filter(|d| !d.as_os_str().is_empty()).unwrap_or(std::path::Path::new("."));
    for n in 0..1000u32 {
        let tmp = dir.join(format!("{name}.{}.{n}{suffix}", std::process::id()));
        match std::fs::OpenOptions::new().write(true).create_new(true).open(&tmp) {
            Ok(f) => return Ok((f, tmp)),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, "no free temporary name"))
}

fn download(json: bool, url: &str, output: &str) -> ExitCode {
    let resp = match minreq::get(url).send_lazy() {
        Ok(r) => r,
        Err(e) => return fail(json, &e.to_string()),
    };
    if !(200..300).contains(&resp.status_code) {
        return fail(json, &format!("{url}: HTTP {}", resp.status_code));
    }
    let mut tmp = std::path::PathBuf::new();
    let result = (|| -> std::io::Result<()> {
        let (file, name) = create_beside(std::path::Path::new(output), ".part")?;
        tmp = name;
        let mut f = std::io::BufWriter::new(file);
        for byte in resp {
            let (b, _) = byte.map_err(std::io::Error::other)?;
            f.write_all(&[b])?;
        }
        // Written (the buffer flushed) and closed, not synced to disk (as std/fetch and curl).
        drop(f.into_inner()?);
        std::fs::rename(&tmp, output)
    })();
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            if !tmp.as_os_str().is_empty() {
                let _ = std::fs::remove_file(&tmp);
            }
            fail(json, &e.to_string())
        }
    }
}

fn config(json: bool, key: &str, value: Option<String>) -> ExitCode {
    let path = match std::env::var("RELMAN_MIN_CONFIG") {
        Ok(p) => p,
        Err(_) => {
            let base = std::env::var("XDG_CONFIG_HOME").unwrap_or_else(|_| std::env::var("HOME").unwrap_or_default() + "/.config");
            base + "/relman-min/config.json"
        }
    };
    let mut doc = match std::fs::read_to_string(&path) {
        Ok(t) => match parse_object(&t) {
            Some(d) => d,
            None => return fail(json, &format!("{path}: not a JSON object")),
        },
        // Only a missing file is an empty config.
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Vec::new(),
        Err(e) => return fail(json, &format!("{path}: {e}")),
    };
    match value {
        None => match doc.iter().find(|kv| kv.0 == key) {
            Some(kv) => {
                println!("{}", quote(&kv.1));
                ExitCode::SUCCESS
            }
            None => fail(json, &format!("{key}: not set")),
        },
        Some(v) => {
            doc.retain(|kv| kv.0 != key);
            doc.push((key.to_string(), v));
            let text = format!("{{{}}}", doc.iter().map(|kv| format!("{}:{}", quote(&kv.0), quote(&kv.1))).collect::<Vec<_>>().join(","));
            let dir = std::path::Path::new(&path).parent().unwrap_or(std::path::Path::new("."));
            let r = std::fs::create_dir_all(dir).and_then(|_| {
                let (mut f, tmp) = create_beside(std::path::Path::new(&path), ".tmp")?;
                let w = f.write_all(text.as_bytes()).and_then(|_| {
                    drop(f);
                    std::fs::rename(&tmp, &path)
                });
                if w.is_err() {
                    let _ = std::fs::remove_file(&tmp);
                }
                w
            });
            match r {
                Ok(()) => ExitCode::SUCCESS,
                Err(e) => fail(json, &e.to_string()),
            }
        }
    }
}

fn run(json: bool, command: &[String]) -> ExitCode {
    let got = Arc::new(AtomicUsize::new(0));
    for sig in [signal_hook::consts::SIGINT, signal_hook::consts::SIGTERM] {
        let _ = signal_hook::flag::register_usize(sig, Arc::clone(&got), sig as usize);
    }
    let mut child = match std::process::Command::new(&command[0]).args(&command[1..]).process_group(0).spawn() {
        Ok(c) => c,
        Err(e) => return fail(json, &format!("{}: {e}", command[0])),
    };
    loop {
        match child.try_wait() {
            Ok(Some(st)) => return ExitCode::from(st.code().unwrap_or_else(|| 128 + st.signal().unwrap_or(0)) as u8),
            Ok(None) => {}
            Err(e) => return fail(json, &e.to_string()),
        }
        let sig = got.load(Ordering::Relaxed);
        if sig != 0 {
            unsafe { libc::kill(-(child.id() as i32), libc::SIGTERM) };
            let _ = child.wait();
            return ExitCode::from((128 + sig) as u8);
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

fn main() -> ExitCode {
    use lexopt::prelude::*;
    let mut json = false;
    let mut token = None;
    let mut output = None;
    let mut words: Vec<String> = Vec::new();
    let mut command: Vec<String> = Vec::new();
    let mut parser = lexopt::Parser::from_env();
    loop {
        let arg = match parser.next() {
            Ok(Some(a)) => a,
            Ok(None) => break,
            Err(_) => return usage(),
        };
        match arg {
            Long("json") => json = true,
            Short('V') | Long("version") => {
                println!("relman-min 0.1.0");
                return ExitCode::SUCCESS;
            }
            Short('h') | Long("help") => {
                println!("{USAGE}");
                return ExitCode::SUCCESS;
            }
            Long("token") => match parser.value() {
                Ok(v) => token = v.into_string().ok(),
                Err(_) => return usage(),
            },
            Short('o') => match parser.value() {
                Ok(v) => output = v.into_string().ok(),
                Err(_) => return usage(),
            },
            Value(v) => {
                words.push(v.string().unwrap_or_default());
                if words.len() == 1 && words[0] == "run" {
                    // (everything after `--` is the command)
                    match parser.raw_args() {
                        Ok(raw) => {
                            let rest: Vec<String> = raw.map(|s| s.to_string_lossy().into_owned()).collect();
                            match rest.split_first() {
                                Some((dd, cmd)) if dd == "--" => command = cmd.to_vec(),
                                _ => return usage(),
                            }
                        }
                        Err(_) => return usage(),
                    }
                    break;
                }
            }
            _ => return usage(),
        }
    }
    match words.first().map(String::as_str) {
        Some("api") if words.len() == 2 => api(json, &words[1], token.or_else(|| std::env::var("RELMAN_TOKEN").ok())),
        Some("download") if words.len() == 2 && output.is_some() => download(json, &words[1], &output.unwrap()),
        Some("config") if words.len() == 2 || words.len() == 3 => config(json, &words[1], words.get(2).cloned()),
        Some("run") if !command.is_empty() => run(json, &command),
        _ => usage(),
    }
}
