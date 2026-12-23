#!/bin/sh
# One JSON key-value HTTP service, three implementations, one load:
#
#   pion  examples/http_event_server    std `http` + `net`, one epoll/kqueue event loop per worker thread
#   rust  benchmarks/http_service/rust  tokio multi-thread runtime + hyper 1.x + serde_json
#   go    benchmarks/http_service/go    net/http + encoding/json (standard library only)
#
# Every server gets the same flags (`--workers <w>`: event-loop threads, tokio
# worker threads, GOMAXPROCS) and the same client, examples/http_event_server/
# bench_c1000.c: <conns> keep-alive connections, all open before the first
# request and until the last response, <reqs> requests on each (1 PUT, then
# hits and misses in turn), every response checked, and a final /stats that
# must report exactly the expected counters.
#
#   PIONC=/path/to/pionc sh scripts/bench-http-service.sh [conns=1000] [reqs=2000] [workers=4] [client_threads=4]
#
# BENCH_RUNS=<n> (default 5) sets the timed rounds; there is one warmup round,
# and every round runs the three servers in turn. Reports the median round of
# each server: requests/s, P50/P99 latency, the server's peak RSS and CPU time,
# the stripped binary and the clean build time (dependencies fetched before the
# clock starts; Go's standard-library build cache is warm, as in
# bench-v2-compile.sh). Writes out/http-service-results.json.
set -eu

export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/go/bin:$PATH"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
B="$ROOT_DIR/benchmarks/http_service"
EX="$ROOT_DIR/examples/http_event_server"
OUT_DIR="$ROOT_DIR/out"
PIONC="${PIONC:-$OUT_DIR/pionc2}"
CONNS="${1:-1000}"
REQS="${2:-2000}"
WORKERS="${3:-4}"
THREADS="${4:-4}"
RUNS="${BENCH_RUNS:-5}"
CC="${CC:-cc}"
mkdir -p "$OUT_DIR"

W=$(mktemp -d "${TMPDIR:-/tmp}/pion-bench-http.XXXXXX")
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/samples"

# 1,000 sockets per process need more than the common 1024 soft limit.
ulimit -n 65536 2>/dev/null || ulimit -n "$(ulimit -Hn)" 2>/dev/null || true

now_ms() {
  python3 -c 'import time; print(int(time.time() * 1000))'
}

file_bytes() {
  wc -c < "$1" | tr -d ' '
}

load_1min() {
  if [ -r /proc/loadavg ]; then
    cut -d' ' -f1 /proc/loadavg
  else
    sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}'
  fi
}

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# Middle (index n/2 of the sorted values), smallest and largest of the numbers
# on stdin: "<median> <min> <max>".
median_min_max() {
  sort -n | awk '{ a[NR] = $1 } END { print a[int(NR / 2) + 1], a[1], a[NR] }'
}

CPU_BRAND=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || sed -n 's/^model name[^:]*: *//p' /proc/cpuinfo 2>/dev/null | head -n 1)
[ -n "$CPU_BRAND" ] || CPU_BRAND=$(uname -m)
CPU_CORES=$(sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
OS_VER=$(uname -srm)
PION_VER=$("$PIONC" --version 2>&1 | head -n 1)
RUST_VER=$(rustc --version 2>&1 | head -n 1)
GO_VER=$(go version 2>&1 | head -n 1)
CC_VER=$("$CC" --version 2>&1 | head -n 1)
# The AFK-surf/pion commit the compiler was built from: this checkout's HEAD,
# or PION_COMMIT when PIONC is a prebuilt toolchain of another commit.
PION_COMMIT="${PION_COMMIT:-$(git -C "$ROOT_DIR" rev-parse HEAD 2>/dev/null || echo "unknown")}"
RUN_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
LOAD_START=$(load_1min)

echo "================================================================="
echo " HTTP key-value service: Pion vs Rust (tokio + hyper) vs Go (net/http)"
echo "================================================================="
echo "Host   : $CPU_BRAND ($CPU_CORES cores) | $OS_VER"
echo "Pion   : $PION_VER"
echo "Rust   : $RUST_VER"
echo "Go     : $GO_VER"
echo "Load   : $CONNS keep-alive connections x $REQS requests, $WORKERS server workers, $THREADS client threads"
echo "Rounds : 1 warmup + $RUNS timed, servers interleaved | 1-min load $LOAD_START"
echo "================================================================="

# ---------------------------------------------------------------------------
# 1. Clean builds (timed), stripped sizes
# ---------------------------------------------------------------------------
echo ">>> Building the client and the three servers..."
"$CC" -O2 -pthread -o "$W/bin/client" "$EX/bench_c1000.c"
"$CC" -O2 -o "$W/bin/bench_measure" "$ROOT_DIR/benchmarks/tools/bench_measure.c"

T0=$(now_ms)
PION_CACHE_DIR="$W/pion-cas" "$PIONC" build --release -o "$W/bin/pion" "$EX"
T1=$(now_ms)
BUILD_pion=$((T1 - T0))

# Third-party crates are downloaded before the clock starts; compiling them is
# part of the build.
(cd "$B/rust" && cargo fetch --locked -q)
T0=$(now_ms)
(cd "$B/rust" && CARGO_TARGET_DIR="$W/target" cargo build --release --locked --offline -q)
T1=$(now_ms)
BUILD_rust=$((T1 - T0))
cp "$W/target/release/bench-http-service" "$W/bin/rust"

# Warm Go's standard-library build cache, then time a build of the service
# itself (a changed source file, so the main package is compiled, not replayed).
export GOCACHE="$W/go-cache" GOFLAGS=
cp -R "$B/go" "$W/go-src"
(cd "$W/go-src" && go build -o "$W/bin/go-warm" .)
printf '\n// build %s\n' "$RUN_DATE" >> "$W/go-src/main.go"
T0=$(now_ms)
(cd "$W/go-src" && go build -o "$W/bin/go" .)
T1=$(now_ms)
BUILD_go=$((T1 - T0))

LANGS="pion rust go"
for lang in $LANGS; do
  cp "$W/bin/$lang" "$W/bin/$lang.stripped"
  strip "$W/bin/$lang.stripped" 2>/dev/null || true
done

# ---------------------------------------------------------------------------
# 2. Load rounds
# ---------------------------------------------------------------------------
TOTAL=$((CONNS * REQS + 1))

# Runs one server under the load once; prints "<qps> <p50_us> <p99_us> <max_us> <rss_kb> <cpu_ms>".
run_one() {
  lang="$1"
  rm -f "$W/port.fifo"
  mkfifo "$W/port.fifo"
  rm -f "$W/port.seen"
  # Peak RSS and CPU time of the server process, through a small C launcher.
  # A server that exits before its port was read (it failed to start) must not
  # leave `read` below blocked on the FIFO forever: write -1 in its place. The
  # read-write open cannot block, and the descriptor stays open until the
  # reader has taken the line.
  {
    "$W/bin/bench_measure" usage "$W/usage" -- "$W/bin/$lang" --port 0 --workers "$WORKERS" \
      --max-reqs "$TOTAL" --port-file "$W/port.fifo" > "$W/server.out" 2> "$W/server.err"
    if [ ! -e "$W/port.seen" ]; then
      exec 3<> "$W/port.fifo"
      echo -1 >&3
      while [ ! -e "$W/port.seen" ]; do sleep 1; done
    fi
  } &
  srv=$!
  read port < "$W/port.fifo"
  : > "$W/port.seen"
  if [ "$port" = "-1" ]; then
    wait "$srv" || true
    echo "FAIL: $lang did not start" >&2
    sed 's/^/  /' "$W/server.err" | head -n 40 >&2
    exit 1
  fi
  set +e
  "$W/bin/client" "$port" "$CONNS" "$REQS" "$THREADS" > "$W/client.json"
  client_rc=$?
  set -e
  wait "$srv"
  read srv_rc rss_kb cpu_ms < "$W/usage"
  if [ "$client_rc" -ne 0 ] || [ "$srv_rc" -ne 0 ]; then
    echo "FAIL: $lang (client rc=$client_rc, server rc=$srv_rc)" >&2
    cat "$W/client.json" >&2
    sed 's/^/  /' "$W/server.err" | head -n 40 >&2
    exit 1
  fi
  field() {
    sed -n "s/.*\"$1\":\\([0-9.]*\\).*/\\1/p" "$W/client.json"
  }
  echo "$(field qps) $(field p50_us) $(field p99_us) $(field max_us) $rss_kb $cpu_ms"
}

echo "  (per round: requests/s, p50 us, p99 us, max us, server peak RSS KiB, server CPU ms)"
round=0
while [ "$round" -le "$RUNS" ]; do
  for lang in $LANGS; do
    line=$(run_one "$lang")
    if [ "$round" -gt 0 ]; then
      echo "$line" >> "$W/samples/$lang"
      echo "  round $round  $lang  $line"
    fi
  done
  round=$((round + 1))
done
LOAD_END=$(load_1min)

# ---------------------------------------------------------------------------
# 3. Report (the median round of each column) and JSON
# ---------------------------------------------------------------------------
col() {
  awk -v c="$2" '{ print $c }' "$W/samples/$1" | median_min_max
}

impl_of() {
  case "$1" in
    pion) echo "examples/http_event_server: std http + net, one epoll/kqueue event loop per worker thread" ;;
    rust) echo "benchmarks/http_service/rust: tokio multi-thread runtime + hyper 1.x + serde_json" ;;
    go)   echo "benchmarks/http_service/go: net/http + encoding/json (standard library)" ;;
  esac
}

JSON_OUT="$OUT_DIR/http-service-results.json"
{
  printf '{\n'
  printf '  "suite": "http_service",\n'
  printf '  "pion_commit": "%s",\n' "$PION_COMMIT"
  printf '  "date": "%s",\n' "$RUN_DATE"
  printf '  "method": {\n'
  printf '    "connections": %s,\n' "$CONNS"
  printf '    "requests_per_connection": %s,\n' "$REQS"
  printf '    "requests": %s,\n' "$((CONNS * REQS))"
  printf '    "server_workers": %s,\n' "$WORKERS"
  printf '    "client_threads": %s,\n' "$THREADS"
  printf '    "warmup_rounds": 1,\n'
  printf '    "timed_rounds": %s,\n' "$RUNS"
  printf '    "interleaved": true,\n'
  printf '    "statistic": "median of the timed rounds, per column; qps_min and qps_max give the spread"\n'
  printf '  },\n'
  printf '  "host": {\n'
  printf '    "cpu": "%s",\n' "$(json_escape "$CPU_BRAND")"
  printf '    "cores": %s,\n' "$CPU_CORES"
  printf '    "os": "%s",\n' "$(json_escape "$OS_VER")"
  printf '    "load_1min_start": %s,\n' "${LOAD_START:-null}"
  printf '    "load_1min_end": %s\n' "${LOAD_END:-null}"
  printf '  },\n'
  printf '  "toolchains": {\n'
  printf '    "pion": "%s",\n' "$(json_escape "$PION_VER")"
  printf '    "rust": "%s",\n' "$(json_escape "$RUST_VER")"
  printf '    "go": "%s",\n' "$(json_escape "$GO_VER")"
  printf '    "client_cc": "%s"\n' "$(json_escape "$CC_VER")"
  printf '  },\n'
  printf '  "servers": [\n'
  first=1
  for lang in $LANGS; do
    set -- $(col "$lang" 1); qps="$1"; qps_min="$2"; qps_max="$3"
    set -- $(col "$lang" 2); p50="$1"
    set -- $(col "$lang" 3); p99="$1"
    set -- $(col "$lang" 5); rss="$1"
    set -- $(col "$lang" 6); cpu="$1"
    eval "build=\$BUILD_$lang"
    [ "$first" -eq 1 ] || printf ',\n'
    first=0
    awk -v lang="$lang" -v impl="$(impl_of "$lang")" -v qps="$qps" -v qmin="$qps_min" -v qmax="$qps_max" \
      -v p50="$p50" -v p99="$p99" -v rss="$rss" -v cpu="$cpu" -v reqs="$((CONNS * REQS))" -v build="$build" \
      -v size="$(file_bytes "$W/bin/$lang")" -v stripped="$(file_bytes "$W/bin/$lang.stripped")" 'BEGIN {
        printf "    {\"lang\":\"%s\",\"impl\":\"%s\",\"qps\":%d,\"qps_min\":%d,\"qps_max\":%d,", lang, impl, qps, qmin, qmax
        printf "\"p50_ms\":%.3f,\"p99_ms\":%.3f,\"peak_rss_mb\":%.2f,", p50 / 1000, p99 / 1000, rss / 1024
        printf "\"server_cpu_ms\":%d,\"server_cpu_us_per_request\":%.2f,", cpu, cpu * 1000 / reqs
        printf "\"binary_bytes\":%d,\"stripped_bytes\":%d,\"clean_build_ms\":%d}", size, stripped, build
      }'
  done
  printf '\n  ]\n'
  printf '}\n'
} > "$JSON_OUT"
python3 "$ROOT_DIR/scripts/bench-tables.py" --stamp-hashes "$JSON_OUT" --suite http_service

echo ""
echo "| Server | Requests/s (min–max) | P50 (ms) | P99 (ms) | Peak RSS (MB) | Server CPU per request (µs) | Stripped binary | Clean build (ms) |"
echo "|---|---:|---:|---:|---:|---:|---:|---:|"
for lang in $LANGS; do
  set -- $(col "$lang" 1); qps="$1"; qps_min="$2"; qps_max="$3"
  set -- $(col "$lang" 2); p50="$1"
  set -- $(col "$lang" 3); p99="$1"
  set -- $(col "$lang" 5); rss="$1"
  set -- $(col "$lang" 6); cpu="$1"
  eval "build=\$BUILD_$lang"
  awk -v lang="$lang" -v qps="$qps" -v qmin="$qps_min" -v qmax="$qps_max" -v p50="$p50" -v p99="$p99" \
    -v rss="$rss" -v cpu="$cpu" -v reqs="$((CONNS * REQS))" -v build="$build" \
    -v stripped="$(file_bytes "$W/bin/$lang.stripped")" 'BEGIN {
      printf "| %s | %d (%d–%d) | %.2f | %.2f | %.2f | %.2f | %.1f KB | %d |\n",
        lang, qps, qmin, qmax, p50 / 1000, p99 / 1000, rss / 1024, cpu * 1000 / reqs, stripped / 1024, build
    }'
done
echo ""
echo "1-min load $LOAD_START -> $LOAD_END. JSON results written to: $JSON_OUT"
