//! The same JSON key-value service as examples/http_event_server, written the
//! way a Rust service usually is: the tokio multi-thread runtime, hyper 1.x
//! (HTTP/1.1, one task per connection), a `Mutex<HashMap>`, atomic counters and
//! serde_json.
//!
//!   bench-http-service --port <p> --workers <w> [--max-reqs <n>] [--port-file <path>]
//!
//! `--workers` sets tokio's worker threads, the counterpart of the Pion
//! server's event-loop threads. With `--port 0` the kernel picks the port; it
//! is written to `--port-file` (which may be a FIFO) once the listener is up.
//! With `--max-reqs <n>` the server stops after the n-th request has been
//! answered and prints the final `/stats` JSON.

use std::collections::HashMap;
use std::convert::Infallible;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::body::Incoming;
use hyper::header::{HeaderValue, CONTENT_TYPE};
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use hyper_util::server::graceful::GracefulShutdown;
use percent_encoding::percent_decode_str;
use serde::{Deserialize, Serialize};
use tokio::net::TcpListener;
use tokio::sync::Notify;

struct Service {
    store: Mutex<HashMap<String, String>>,
    total_reqs: AtomicI64,
    hits: AtomicI64,
    misses: AtomicI64,
    puts: AtomicI64,
    bad_requests: AtomicI64,
    accepted: AtomicI64,
    max_reqs: i64,
    done: Notify,
}

#[derive(Serialize)]
struct StatsResp {
    total_reqs: i64,
    keys: usize,
    hits: i64,
    misses: i64,
    puts: i64,
    bad_requests: i64,
    accepted: i64,
}

#[derive(Deserialize)]
struct PutReq {
    value: Option<String>,
}

#[derive(Serialize)]
struct ItemResp<'a> {
    key: &'a str,
    value: &'a str,
}

#[derive(Serialize)]
struct OkResp<'a> {
    ok: bool,
    key: &'a str,
}

#[derive(Serialize)]
struct HealthResp {
    ok: bool,
    service: &'static str,
}

#[derive(Serialize)]
struct ErrResp<'a> {
    error: &'a str,
}

impl Service {
    fn stats(&self) -> StatsResp {
        StatsResp {
            total_reqs: self.total_reqs.load(Ordering::Relaxed),
            keys: self.store.lock().unwrap().len(),
            hits: self.hits.load(Ordering::Relaxed),
            misses: self.misses.load(Ordering::Relaxed),
            puts: self.puts.load(Ordering::Relaxed),
            bad_requests: self.bad_requests.load(Ordering::Relaxed),
            accepted: self.accepted.load(Ordering::Relaxed),
        }
    }

    fn bad_request(&self, msg: &str) -> Response<Full<Bytes>> {
        self.bad_requests.fetch_add(1, Ordering::Relaxed);
        json(StatusCode::BAD_REQUEST, &ErrResp { error: msg })
    }
}

fn json<T: Serialize>(status: StatusCode, v: &T) -> Response<Full<Bytes>> {
    let body = serde_json::to_vec(v).unwrap();
    let mut resp = Response::new(Full::new(Bytes::from(body)));
    *resp.status_mut() = status;
    resp.headers_mut()
        .insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    resp
}

fn not_allowed() -> Response<Full<Bytes>> {
    json(
        StatusCode::METHOD_NOT_ALLOWED,
        &ErrResp {
            error: "method not allowed",
        },
    )
}

async fn route(svc: &Service, req: Request<Incoming>) -> Response<Full<Bytes>> {
    let path = req.uri().path().to_owned();
    if path == "/health" {
        if req.method() != Method::GET {
            return not_allowed();
        }
        return json(
            StatusCode::OK,
            &HealthResp {
                ok: true,
                service: "rust-hyper-kv",
            },
        );
    }
    if path == "/stats" {
        if req.method() != Method::GET {
            return not_allowed();
        }
        return json(StatusCode::OK, &svc.stats());
    }
    if let Some(raw) = path.strip_prefix("/kv/") {
        let key = match percent_decode_str(raw).decode_utf8() {
            Ok(k) if !k.is_empty() && !k.contains('/') => k.into_owned(),
            _ => return svc.bad_request("invalid key"),
        };
        if req.method() == Method::PUT {
            let body = match req.into_body().collect().await {
                Ok(b) => b.to_bytes(),
                Err(_) => return svc.bad_request("unreadable body"),
            };
            let value = match serde_json::from_slice::<PutReq>(&body) {
                Ok(PutReq { value: Some(v) }) => v,
                Ok(PutReq { value: None }) => return svc.bad_request("missing field `value`"),
                Err(e) => return svc.bad_request(&format!("invalid json: {e}")),
            };
            svc.store.lock().unwrap().insert(key.clone(), value);
            svc.puts.fetch_add(1, Ordering::Relaxed);
            return json(StatusCode::OK, &OkResp { ok: true, key: &key });
        }
        if req.method() == Method::GET {
            let found = svc.store.lock().unwrap().get(&key).cloned();
            return match found {
                Some(v) => {
                    svc.hits.fetch_add(1, Ordering::Relaxed);
                    json(
                        StatusCode::OK,
                        &ItemResp {
                            key: &key,
                            value: &v,
                        },
                    )
                }
                None => {
                    svc.misses.fetch_add(1, Ordering::Relaxed);
                    json(StatusCode::NOT_FOUND, &ErrResp { error: "not found" })
                }
            };
        }
        return not_allowed();
    }
    json(
        StatusCode::NOT_FOUND,
        &ErrResp {
            error: &format!("no route for {path}"),
        },
    )
}

async fn handle(
    svc: Arc<Service>,
    req: Request<Incoming>,
) -> Result<Response<Full<Bytes>>, Infallible> {
    let n = svc.total_reqs.fetch_add(1, Ordering::Relaxed) + 1;
    let resp = route(&svc, req).await;
    if svc.max_reqs > 0 && n >= svc.max_reqs {
        svc.done.notify_one();
    }
    Ok(resp)
}

struct Options {
    port: u16,
    workers: usize,
    max_reqs: i64,
    port_file: String,
}

fn parse_options() -> Result<Options, String> {
    let mut opts = Options {
        port: 0,
        workers: 4,
        max_reqs: 0,
        port_file: String::new(),
    };
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        let v = args.next().ok_or_else(|| format!("missing value for {a}"))?;
        let bad = || format!("invalid number for {a}: {v}");
        match a.as_str() {
            "--port" => opts.port = v.parse().map_err(|_| bad())?,
            "--workers" => opts.workers = v.parse().map_err(|_| bad())?,
            "--max-reqs" => opts.max_reqs = v.parse().map_err(|_| bad())?,
            "--port-file" => opts.port_file = v,
            _ => return Err(format!("unknown option {a}")),
        }
    }
    if opts.workers < 1 || opts.workers > 64 {
        return Err("need --workers 1..64".to_owned());
    }
    Ok(opts)
}

async fn serve(opts: Options) -> std::io::Result<()> {
    let svc = Arc::new(Service {
        store: Mutex::new(HashMap::new()),
        total_reqs: AtomicI64::new(0),
        hits: AtomicI64::new(0),
        misses: AtomicI64::new(0),
        puts: AtomicI64::new(0),
        bad_requests: AtomicI64::new(0),
        accepted: AtomicI64::new(0),
        max_reqs: opts.max_reqs,
        done: Notify::new(),
    });
    let listener = TcpListener::bind(("127.0.0.1", opts.port)).await?;
    let bound = listener.local_addr()?.port();
    eprintln!(
        "rust-hyper-kv listening on 127.0.0.1:{bound} workers={}",
        opts.workers
    );
    if !opts.port_file.is_empty() {
        if let Err(e) = std::fs::write(&opts.port_file, format!("{bound}\n")) {
            eprintln!("write port file: {e}");
        }
    }

    let graceful = GracefulShutdown::new();
    loop {
        tokio::select! {
            accepted = listener.accept() => {
                let (stream, _) = accepted?;
                stream.set_nodelay(true)?;
                svc.accepted.fetch_add(1, Ordering::Relaxed);
                let svc = svc.clone();
                let conn = http1::Builder::new().serve_connection(
                    TokioIo::new(stream),
                    service_fn(move |req| handle(svc.clone(), req)),
                );
                let conn = graceful.watch(conn);
                tokio::spawn(async move {
                    let _ = conn.await;
                });
            }
            _ = svc.done.notified() => break,
        }
    }
    drop(listener);
    // Lets the last response finish before the connections are closed.
    if tokio::time::timeout(Duration::from_secs(5), graceful.shutdown())
        .await
        .is_err()
    {
        eprintln!("shutdown: connections still open after 5 s");
    }
    println!("{}", serde_json::to_string(&svc.stats()).unwrap());
    Ok(())
}

fn main() {
    let opts = match parse_options() {
        Ok(o) => o,
        Err(e) => {
            eprintln!("error: {e}");
            eprintln!(
                "usage: bench-http-service --port <p> --workers <w> [--max-reqs <n>] [--port-file <path>]"
            );
            std::process::exit(2);
        }
    };
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(opts.workers)
        .enable_all()
        .build()
        .expect("tokio runtime");
    if let Err(e) = rt.block_on(serve(opts)) {
        eprintln!("serve: {e}");
        std::process::exit(1);
    }
}
