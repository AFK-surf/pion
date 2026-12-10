# HTTP service benchmark: Pion vs Rust vs Go

`sh scripts/bench-http-service.sh` builds one JSON key-value service three
times and puts each under the same load on the same machine:

| | Implementation | Concurrency model |
|---|---|---|
| Pion | [`examples/http_event_server`](../../examples/http_event_server) (std `http` + `net` + `json`) | one `epoll`/`kqueue` event loop per worker thread, `SO_REUSEPORT` listeners |
| Rust | [`rust/`](rust) (`tokio` multi-thread runtime, `hyper` 1.x, `serde_json`) | one task per connection, work-stealing worker threads |
| Go | [`go/`](go) (`net/http`, `encoding/json`: standard library only) | one goroutine per connection on the runtime's netpoller |

All three expose the same routes (`PUT`/`GET /kv/<key>`, `/health`, `/stats`),
keep the store in a mutex-guarded hash map, count requests with atomics, and
take the same flags. `--workers 4` means 4 event-loop threads, 4 tokio worker
threads and `GOMAXPROCS=4`.

The client, [`bench_c1000.c`](../../examples/http_event_server/bench_c1000.c),
opens 1,000 keep-alive connections before the first request and keeps them all
open until the last response. Each connection sends its requests one after
another (1 `PUT`, then hits and misses in turn), every response is checked, and
a final `/stats` must report exactly the expected counters, so a server that
drops or miscounts a request fails the run.

Reported per server, as the median of the timed rounds (the servers take turns
within each round): requests per second, P50 and P99 latency, the server's peak
RSS and its CPU time per request, the stripped binary, and the clean build time.

Notes on fairness:

- The Rust and Go servers are written the way services in those languages
  usually are, with their most common HTTP stack, not tuned for this load.
  The Pion server is the repository's existing example.
- The responses are not byte-identical: `hyper` and `net/http` add a `Date` header to every response (both cache the formatted date), the Pion server sends only `Content-Type`, `Content-Length` and `Connection`. The bodies are the same.
- Clean build: third-party crates are downloaded before the clock starts but
  compiled inside it; Go builds with a warm standard-library cache (as in
  `bench-v2-compile.sh`); Pion builds with an empty cache, standard library
  included.
- Peak RSS and CPU time come from `wait4` in a small C launcher
  (`benchmarks/tools/bench_measure.c usage`). A Python wrapper must not be used
  for this: `ru_maxrss` after fork + exec is the larger of the child before and
  after exec, so every server would report the interpreter's ~10 MB.
- The load has to run for seconds, not milliseconds. 1,000 connections × 40
  requests finish in about 50 ms on an idle 8-core machine; the default here is
  1,000 × 2,000 (2 million requests, about 3 s per round).
- Server and client share the machine (4 + 4 threads), so the client's speed
  bounds what any server can show. The CPU time per request does not depend on
  the client.

The latest results are in [`../README.md`](../README.md) and, machine-readable,
in [`../results/http-service.linux-x86_64.json`](../results/http-service.linux-x86_64.json).
