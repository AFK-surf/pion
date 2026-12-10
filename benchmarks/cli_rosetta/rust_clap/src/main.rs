//! relman-min (SPEC.md) with clap (derive), ureq and serde_json.
use clap::{Parser, Subcommand};
use std::io::Write;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

#[derive(Parser)]
#[command(name = "relman-min", version, about = "Download, configure and run")]
struct Cli {
    /// Print JSON instead of text
    #[arg(long, global = true)]
    json: bool,
    #[command(subcommand)]
    command: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// GET a URL and print the body
    Api {
        url: String,
        #[arg(long, env = "RELMAN_TOKEN")]
        token: Option<String>,
    },
    /// Stream a URL into a file
    Download {
        url: String,
        #[arg(short = 'o')]
        output: String,
    },
    /// Read or set a config key
    Config { key: String, value: Option<String> },
    /// Run a command and exit with its code
    Run {
        #[arg(last = true, required = true)]
        command: Vec<String>,
    },
}

fn fail(json: bool, msg: &str) -> ExitCode {
    if json {
        eprintln!("{}", serde_json::json!({ "error": msg }));
    } else {
        eprintln!("relman-min: {msg}");
    }
    ExitCode::from(1)
}

fn agent() -> ureq::Agent {
    ureq::Agent::config_builder().http_status_as_error(false).build().into()
}

fn api(json: bool, url: &str, token: Option<String>) -> ExitCode {
    let mut req = agent().get(url);
    if let Some(t) = token {
        req = req.header("Authorization", format!("Bearer {t}"));
    }
    match req.call() {
        Ok(mut resp) => {
            let status = resp.status().as_u16();
            let body = match resp.body_mut().read_to_string() {
                Ok(b) => b,
                Err(e) => return fail(json, &e.to_string()),
            };
            let mut out = std::io::stdout().lock();
            if json {
                let _ = writeln!(out, "{}", serde_json::json!({ "status": status, "body": body }));
            } else {
                let _ = out.write_all(body.as_bytes());
            }
            if (200..300).contains(&status) { ExitCode::SUCCESS } else { ExitCode::from(1) }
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
    match agent().get(url).call() {
        Ok(mut resp) if resp.status().is_success() => {
            let (mut f, tmp) = match create_beside(std::path::Path::new(output), ".part") {
                Ok(x) => x,
                Err(e) => return fail(json, &e.to_string()),
            };
            // Written and closed, not synced to disk (as std/fetch and curl).
            let result = std::io::copy(&mut resp.body_mut().as_reader(), &mut f).and_then(|_| {
                drop(f);
                std::fs::rename(&tmp, output)
            });
            match result {
                Ok(()) => ExitCode::SUCCESS,
                Err(e) => {
                    let _ = std::fs::remove_file(&tmp);
                    fail(json, &e.to_string())
                }
            }
        }
        Ok(resp) => fail(json, &format!("{url}: HTTP {}", resp.status().as_u16())),
        Err(e) => fail(json, &e.to_string()),
    }
}

fn config_path() -> std::path::PathBuf {
    match std::env::var_os("RELMAN_MIN_CONFIG") {
        Some(p) => p.into(),
        None => {
            let base = std::env::var_os("XDG_CONFIG_HOME")
                .map(std::path::PathBuf::from)
                .unwrap_or_else(|| std::path::PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".config"));
            base.join("relman-min").join("config.json")
        }
    }
}

fn config(json: bool, key: &str, value: Option<String>) -> ExitCode {
    let path = config_path();
    let mut doc: serde_json::Map<String, serde_json::Value> = match std::fs::read(&path) {
        Ok(b) => match serde_json::from_slice(&b) {
            Ok(m) => m,
            Err(_) => return fail(json, &format!("{}: not a JSON object", path.display())),
        },
        // Only a missing file is an empty config.
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => serde_json::Map::new(),
        Err(e) => return fail(json, &format!("{}: {e}", path.display())),
    };
    // A JSON object of strings only: written back, another value could
    // change (serde_json reads a long fraction as an f64).
    if doc.values().any(|v| !v.is_string()) {
        return fail(json, &format!("{}: not a JSON object of strings", path.display()));
    }
    match value {
        None => match doc.get(key) {
            Some(v) => {
                println!("{v}");
                ExitCode::SUCCESS
            }
            None => fail(json, &format!("{key}: not set")),
        },
        Some(v) => {
            doc.shift_remove(key);
            doc.insert(key.to_string(), serde_json::Value::String(v));
            let dir = path.parent().unwrap_or(std::path::Path::new("."));
            let r = std::fs::create_dir_all(dir).and_then(|_| {
                let (mut f, tmp) = create_beside(&path, ".tmp")?;
                let w = std::io::Write::write_all(&mut f, &serde_json::to_vec(&doc).unwrap()).and_then(|_| {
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
            Ok(Some(st)) => {
                let code = st.code().unwrap_or_else(|| 128 + st.signal().unwrap_or(0));
                return ExitCode::from(code as u8);
            }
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
    let cli = Cli::parse();
    match cli.command {
        Cmd::Api { url, token } => api(cli.json, &url, token),
        Cmd::Download { url, output } => download(cli.json, &url, &output),
        Cmd::Config { key, value } => config(cli.json, &key, value),
        Cmd::Run { command } => run(cli.json, &command),
    }
}
