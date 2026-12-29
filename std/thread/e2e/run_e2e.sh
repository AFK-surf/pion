#!/bin/sh
set -eu

# std/thread under a C host (host.c, with its own `main`) that calls the library
# in lib/ (Linux, macOS, Windows MSYS2):
#   1. start from an entry that is not `#any_thread`, before anything else
#      entered the runtime, with both threads working on shared strings; start,
#      send, stop and restart through `#any_thread` entries, also from another
#      host thread; detach; the host's `main` returning over a waiting thread
#      and over threads that allocate, free and lock;
#      a system that refuses every thread (`Err`, no abort).
#   2. joining oneself, and joining a detached thread, panic.
#   3. Thousands of detached threads under a limit on the address space that
#      holds the stacks of a few hundred (Linux).
#   4. 1 under ASan (with LSan on Linux) and TSan. A thread neither
#      joined nor detached is a leak LSan reports.
#   5. What a thread must not have is E_NOT_SEND, through `thread::start`,
#      `spawn`, `Pool::submit` and `Pool::submit_blocking`; `Thread`'s internal
#      fields are private (`E_PRIVATE_FIELD`).
#   6. `--profile=cpu` shows the samples of such a thread and those of `main`
#      with their callers (prof/; Linux and macOS); `Pool` host driver
#      (`pool_host.c`, `lib/pool_lib.pion`) checks `race`, `basic`, `rejected`,
#      `reuse`, `exit-busy` and thread-refusal under normal, ASan and TSan builds.
# PION_THREAD_E2E_STRESS=<n> repeats the runs of 1 that end with threads alive
# or just ended, n times each, checking the exit code and all output
# (scripts/e2e-stress-env.sh; default 1).
PIONC="${1:-}"
if [ -z "$PIONC" ] || [ ! -x "$PIONC" ]; then
  echo "usage: $0 <path-to-pionc>" >&2
  exit 1
fi

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
E2E_DIR="$ROOT_DIR/std/thread/e2e"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL: std/thread e2e: $1" >&2
  exit 1
}

OS=$(uname -s)
case "$OS" in
  MINGW* | MSYS* | CYGWIN*) CC_BIN="${CC:-gcc}" SYS_LIBS="-lws2_32 -lm" ;;
  *) CC_BIN="${CC:-cc}" SYS_LIBS="-lm -lpthread" ;;
esac
RT="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
[ -s "$RT" ] || fail "no runtime archive at $RT (set PION_RT_LIB)"

"$PIONC" build --release --no-main --emit-staticlib "$TMP_DIR/libhost.a" "$E2E_DIR/lib"

# link <name> <runtime archive> <cc flags...>: <name>.exe and <name>_refuse.exe
link() {
  _name=$1
  _rt=$2
  shift 2
  # shellcheck disable=SC2086
  "$CC_BIN" -O1 -g -Wall -Wextra -Werror "$@" "$E2E_DIR/host.c" "$TMP_DIR/libhost.a" "$_rt" $SYS_LIBS \
    -o "$TMP_DIR/$_name.exe"
  # shellcheck disable=SC2086
  "$CC_BIN" -O1 -g -Wall -Wextra -Werror -DREFUSE "$@" "$E2E_DIR/host.c" "$TMP_DIR/libhost.a" "$_rt" $SYS_LIBS \
    -o "$TMP_DIR/${_name}_refuse.exe"
}

pool_link() {
  _name=$1
  _rt=$2
  shift 2
  if [ "$OS" = Linux ]; then
    # shellcheck disable=SC2086
    "$CC_BIN" -O1 -g -Wall -Wextra -Werror "$@" \
      -Wl,--wrap=pthread_create -Wl,--wrap=pion_thread_pack_task \
      -Wl,--wrap=pion_thread_run_task -Wl,--wrap=pion_thread_drop_task \
      "$E2E_DIR/pool_host.c" "$TMP_DIR/libhost.a" "$_rt" $SYS_LIBS \
      -o "$TMP_DIR/pool_${_name}.exe"
  elif [ "$OS" = Darwin ]; then
    # shellcheck disable=SC2086
    "$CC_BIN" -O1 -g -Wall -Wextra -Werror "$@" \
      "$E2E_DIR/pool_host.c" "$TMP_DIR/libhost.a" "$_rt" $SYS_LIBS \
      -o "$TMP_DIR/pool_${_name}.exe"
    # shellcheck disable=SC2086
    "$CC_BIN" -O1 -g -Wall -Wextra -Werror -DREFUSE "$@" \
      "$E2E_DIR/pool_host.c" "$TMP_DIR/libhost.a" "$_rt" $SYS_LIBS \
      -o "$TMP_DIR/pool_${_name}_refuse.exe"
  fi
}

pool_ok() {
  _exe="$TMP_DIR/pool_$1.exe"
  shift
  _rc=0
  _out=$("$_exe" "$@" 2>&1) || _rc=$?
  [ "$_rc" = 0 ] || fail "$_exe $*: exit $_rc: $_out"
}

pool_exits3() {
  _exe="$TMP_DIR/pool_$1.exe"
  shift
  _rc=0
  _out=$("$_exe" "$@" 2>&1) || _rc=$?
  [ "$_rc" = 3 ] && [ -z "$_out" ] || fail "$_exe $*: exit $_rc: $_out"
}

pool_modes() {
  _name=$1
  _rounds=$2
  _per=$3
  if [ "$OS" != Linux ] && [ "$OS" != Darwin ]; then
    return 0
  fi
  pool_ok "$_name" basic 200
  pool_ok "$_name" rejected 50
  pool_ok "$_name" race "$_rounds" "$_per"
  pool_ok "$_name" reuse 20 8
  pool_exits3 "$_name" exit-busy 4
  if [ "$OS" = Linux ]; then
    pool_ok "$_name" refuse 0 20 4 4
    pool_ok "$_name" refuse 2 20 4 4
    pool_ok "$_name" refuse 4 20 4 4
    pool_ok "$_name" refuse 5 20 4 4
  else
    _out=$("$TMP_DIR/pool_${_name}_refuse.exe" 2>&1 | tr -d '\r') || true
    [ "$_out" = "pool refuse ok" ] || fail "pool ${_name} refuse: $_out"
  fi
}

# ok <name> <mode> [n]: the mode's own checks pass.
ok() {
  _exe="$TMP_DIR/$1.exe"
  shift
  _rc=0
  _out=$("$_exe" "$@" 2>&1) || _rc=$?
  [ "$_rc:$(printf '%s' "$_out" | tr -d '\r')" = "0:$1 ok" ] || fail "$_exe $*: exit $_rc: $_out"
}

# exits3 <name> <mode> [n]: `main` returned 3 over running threads, silently.
exits3() {
  _exe="$TMP_DIR/$1.exe"
  shift
  _rc=0
  _out=$("$_exe" "$@" 2>&1) || _rc=$?
  [ "$_rc" = 3 ] && [ -z "$_out" ] || fail "$_exe $*: exit $_rc: $_out"
}

# Everything but the panics, with n threads or rounds.
modes() {
  ok "$1" churn "$2"
  ok "$1" restart
  ok "$1" detached "$3"
  exits3 "$1" running
  exits3 "$1" busy 4
  _out=$("$TMP_DIR/$1_refuse.exe" 2>&1 | tr -d '\r') || true
  [ "$_out" = "refused ok" ] || fail "$1 refuse: $_out"
}

run_host_tests() {
echo "=== [1/6] a C host ==="
link plain "$RT"
# A start that leaves the switch to the new thread fails about every second
# run of `churn`.
for _ in 1 2 3 4 5 6 7 8 9 10; do ok plain churn 100000; done
modes plain 100000 200
pool_link plain "$RT"
pool_modes plain 33 100

echo "=== [2/6] joins that cannot be ==="
panics() {
  _rc=0
  _out=$("$TMP_DIR/plain.exe" "$1" 2>&1) || _rc=$?
  [ "$_rc" != 0 ] || fail "$1: exited 0: $_out"
  case "$_out" in
    *"$2"*) ;;
    *) fail "$1: exit $_rc: $_out" ;;
  esac
}
(
  ulimit -c 0 2>/dev/null || true
  panics join-self "thread::join: a thread cannot join itself"
  panics join-detached "thread::join: the thread is detached"
)

if [ "$OS" = Linux ]; then
  echo "=== [3/6] detached threads are freed as they end ==="
  # 3000 stacks of 8 MiB need 24 GB.
  (
    ulimit -v 4000000
    ok plain detached 3000
  )
else
  echo "=== [3/6] skipped: no address space limit on $OS ==="
fi

STRESS="${PION_THREAD_E2E_STRESS:-1}"
echo "=== [4/6] exits, detaches and first starts, $STRESS times each ==="
# stress <exit code> <all output of a run> <mode> [n]
stress() {
  _want=$1
  _line=$2
  shift 2
  _log="$TMP_DIR/stress_$1.log"
  "$TMP_DIR/plain.exe" times "$STRESS" "$_want" "$@" >"$_log" 2>&1 || fail "$*: $(tail -n 5 "$_log")"
  if [ -z "$_line" ]; then
    [ ! -s "$_log" ] || fail "$*: printed $(head -n 5 "$_log")"
  else
    _out=$(tr -d '\r' <"$_log" | sort | uniq -c | sed 's/^ *//')
    [ "$_out" = "$STRESS $_line" ] || fail "$*: printed $_out"
  fi
}
PIDS=""
stress 0 "churn ok" churn 5000 & PIDS="$PIDS $!"
stress 0 "detached ok" detached 20 & PIDS="$PIDS $!"
stress 3 "" running & PIDS="$PIDS $!"
stress 3 "" busy 4 & PIDS="$PIDS $!"
for _p in $PIDS; do wait "$_p" || fail "stress"; done

}

run_check_tests() {
echo "=== [5/6] what a thread must not have ==="
THREAD_TOML_PATH="$ROOT_DIR/std/thread"
if command -v cygpath >/dev/null 2>&1; then THREAD_TOML_PATH=$(cygpath -m "$THREAD_TOML_PATH"); fi
REJECT="$TMP_DIR/reject"
mkdir -p "$REJECT/dep"
cat > "$REJECT/pion.toml" <<EOF
[package]
name = "thread_reject"
version = "0.1.0"

[dependencies]
thread = { path = "$THREAD_TOML_PATH" }
dep = { path = "dep" }
EOF
cat > "$REJECT/dep/pion.toml" <<EOF
[package]
name = "dep"
version = "0.1.0"

[dependencies]
thread = { path = "$THREAD_TOML_PATH" }
EOF
cat > "$REJECT/dep/dep.pion" <<'EOF'
import "thread"

let seen : Array[Int] = []

/// Changes a mutable top-level `let` of this package.
pub fn touch() -> Unit {
  seen.push(1)
}

pub fn go(move f : () -> Unit) -> Unit {
  let _ = thread::start(f)
}
EOF
cat > "$REJECT/main.pion" <<'EOF'
// Every line marked `// no` hands a thread something it must not have, through
// `thread::start`, `spawn`, `Pool::submit` or `Pool::submit_blocking`:
// `pionc check` must report E_NOT_SEND on each of them and nothing else
// (run_e2e.sh compares the lines).

import "dep"
import "thread"

let hits : Array[Int] = []

let total : AtomicInt = AtomicInt::new(0)

#thread_local
let tl_buf : Array[Int] = [0]

fn tl_touch() -> Unit {
  tl_buf.push(1)
}

fn tl_make_clo() -> () -> Unit {
  let a = tl_buf
  fn() { a.push(1) }
}

fn work() -> Unit {
  hits.push(1)
}

fn twice() -> Unit {
  work()
  work()
}

fn go(move f : () -> Unit) -> Unit {
  let _ = thread::start(f)
}

fn go_spawn(world : World, move f : () -> Unit) -> Unit {
  scope(world, fn(s : Scope) -> Unit { spawn(s, f) })
}

/// Capturing a `move f` parameter inside `spawn` without `move`.
fn go_spawn_wrapped(world : World, move f : () -> Unit) -> Unit {
  scope(world, fn(s : Scope) -> Unit { spawn(s, fn() { f() }) })
}

/// The caller owes that `f` may run on another thread, so it may be captured.
fn go_wrapped(move f : () -> Unit) -> Unit {
  let _ = thread::start(fn() { f() })
}

/// Hands `f` on twice.
fn go_wrapped_twice(move f : () -> Unit) -> Unit {
  go_wrapped(fn() { f() })
}

/// What a thread may have: nothing here is reported.
fn allowed(world : World) -> Unit {
  let n = AtomicInt::new(0)
  let m = Mutex::new([1])
  let _ = thread::start(fn() {
    let _ = n.fetch_add(total.load())
    m.with_lock(fn(a) { a.push(1) })
  })
  go(fn() { n.store(1) })
  dep::go(fn() { n.store(2) })
  go_spawn(world, fn() { n.store(3) })
  go_spawn_wrapped(world, fn() { n.store(3) })
  go_wrapped(fn() { n.store(4) })
  // A Send-only local closure works in both `thread::start` and `spawn`,
  // directly or captured in another closure, without any `move` in this body.
  let set = fn() { n.store(5) }
  let _ = thread::start(set)
  let _ = thread::start(fn() { set() })
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, set)
    spawn(s, fn() { set() })
  })
  // `#thread_local` accessed inside a thread body (named fn, literal, or local closure).
  let _ = thread::start(fn() { tl_buf.push(1) })
  let _ = thread::start(tl_touch)
  let tl_clo = fn() { tl_buf.push(2) }
  let _ = thread::start(tl_clo)
  // `Pool` is `Send`, and `submit`/`submit_blocking` accept `Send` closures.
  match thread::Pool::new(1) {
    Ok(p) => {
      let _ = thread::start(fn() { let _ = p.submit(fn() { n.store(6) }) })
      let _ = p.submit(fn() { n.store(7) })
      let _ = p.submit_blocking(fn() { n.store(8) })
      p.parallel_for(4, fn(i) { let _ = n.fetch_add(i) })
      p.parallel_chunks(4, fn(s, e) { let _ = n.fetch_add(e - s) })
      p.join()
    }
    Err(_) => ()
  }
}

fn start_array() -> Unit {
  let a = [1]
  let _ = thread::start(fn() { a.push(1) }) // no
}

fn spawn_array(world : World) -> Unit {
  let a = [1]
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, fn() { a.push(1) }) // no
  })
}

fn start_map() -> Unit {
  let m : Map[String, Int] = Map::new()
  let _ = thread::start(fn() { m.set("a", 1) }) // no
}

fn spawn_map(world : World) -> Unit {
  let m : Map[String, Int] = Map::new()
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, fn() { m.set("a", 1) }) // no
  })
}

fn start_closure_with_array() -> Unit {
  let a = [1]
  let add = fn() { a.push(1) }
  let _ = thread::start(fn() { add() }) // no
}

fn spawn_closure_with_array(world : World) -> Unit {
  let a = [1]
  let add = fn() { a.push(1) }
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, fn() { add() }) // no
  })
}

fn start_closure_with_map() -> Unit {
  let m : Map[String, Int] = Map::new()
  let add = fn() { m.set("a", 1) }
  let _ = thread::start(fn() { add() }) // no
}

fn spawn_closure_with_map(world : World) -> Unit {
  let m : Map[String, Int] = Map::new()
  let add = fn() { m.set("a", 1) }
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, fn() { add() }) // no
  })
}

fn start_global() -> Unit {
  let _ = thread::start(fn() { hits.push(1) }) // no
}

fn spawn_global(world : World) -> Unit {
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, fn() { hits.push(1) }) // no
  })
}

fn start_global_via_fn() -> Unit {
  let _ = thread::start(fn() { twice() }) // no
}

fn spawn_global_via_fn(world : World) -> Unit {
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, fn() { twice() }) // no
  })
}

fn start_global_via_package() -> Unit {
  let _ = thread::start(fn() { dep::touch() }) // no
}

fn spawn_global_via_package(world : World) -> Unit {
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, fn() { dep::touch() }) // no
  })
}

fn start_named_fn() -> Unit {
  let _ = thread::start(work) // no
}

fn spawn_named_fn(world : World) -> Unit {
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, work) // no
  })
}

fn start_named_fn_of_package() -> Unit {
  let _ = thread::start(dep::touch) // no
}

fn spawn_named_fn_of_package(world : World) -> Unit {
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, dep::touch) // no
  })
}

fn start_local_with_array() -> Unit {
  let a = [1]
  let f = fn() { a.push(1) }
  let _ = thread::start(f) // no
}

fn spawn_local_with_array(world : World) -> Unit {
  let a = [1]
  let f = fn() { a.push(1) }
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, f) // no
  })
}

fn start_local_with_global() -> Unit {
  let f = fn() { hits.push(1) }
  let _ = thread::start(f) // no
}

fn spawn_local_with_global(world : World) -> Unit {
  let f = fn() { hits.push(1) }
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, f) // no
  })
}

fn start_local_named_fn() -> Unit {
  let f = work
  let _ = thread::start(f) // no
}

fn spawn_local_named_fn(world : World) -> Unit {
  let f = work
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, f) // no
  })
}

fn own_fn_array() -> Unit {
  let a = [1]
  go(fn() { a.push(1) }) // no
}

fn own_fn_global() -> Unit {
  go(fn() { hits.push(1) }) // no
}

fn own_fn_named_fn() -> Unit {
  go(work) // no
}

fn own_fn_local_with_array() -> Unit {
  let a = [1]
  let f = fn() { a.push(1) }
  go(f) // no
}

fn other_package_array() -> Unit {
  let a = [1]
  dep::go(fn() { a.push(1) }) // no
}

fn other_package_global() -> Unit {
  dep::go(fn() { hits.push(1) }) // no
}

fn other_package_named_fn() -> Unit {
  dep::go(work) // no
}

fn other_package_local_with_array() -> Unit {
  let a = [1]
  let f = fn() { a.push(1) }
  dep::go(f) // no
}

fn own_fn_spawn_array(world : World) -> Unit {
  let a = [1]
  go_spawn(world, fn() { a.push(1) }) // no
}

fn own_fn_spawn_global(world : World) -> Unit {
  go_spawn(world, fn() { hits.push(1) }) // no
}

fn own_fn_spawn_named_fn(world : World) -> Unit {
  go_spawn(world, work) // no
}

fn own_fn_spawn_local_with_array(world : World) -> Unit {
  let a = [1]
  let f = fn() { a.push(1) }
  go_spawn(world, f) // no
}

fn go_wrapped_array() -> Unit {
  let a = [1]
  go_wrapped(fn() { a.push(1) }) // no
}

fn go_wrapped_global() -> Unit {
  go_wrapped(fn() { hits.push(1) }) // no
}

fn go_wrapped_named_fn() -> Unit {
  go_wrapped(work) // no
}

fn go_wrapped_local() -> Unit {
  let a = [1]
  let f = fn() { a.push(1) }
  go_wrapped(f) // no
}

fn go_wrapped_twice_array() -> Unit {
  let a = [1]
  go_wrapped_twice(fn() { a.push(1) }) // no
}

fn go_wrapped_twice_global() -> Unit {
  go_wrapped_twice(fn() { hits.push(1) }) // no
}

fn go_wrapped_twice_named_fn() -> Unit {
  go_wrapped_twice(work) // no
}

fn go_wrapped_twice_local() -> Unit {
  let a = [1]
  let f = fn() { a.push(1) }
  go_wrapped_twice(f) // no
}

fn nested_array() -> Unit {
  let own = [1]
  let taken = move own
  total.store(taken.length())
  let a = [1]
  let k = fn() { a.push(1) }
  let _ = thread::start(fn() { k() }) // no
}

fn nested_global() -> Unit {
  let own = [1]
  let taken = move own
  total.store(taken.length())
  let k = fn() { hits.push(1) }
  let _ = thread::start(fn() { k() }) // no
}

fn nested_global_via_fn() -> Unit {
  let own = [1]
  let taken = move own
  total.store(taken.length())
  let k = fn() { work() }
  let _ = thread::start(fn() { k() }) // no
}

fn nested_let_mut() -> Unit {
  let own = [1]
  let taken = move own
  total.store(taken.length())
  let mut n = 0
  let k = fn() { n = n + 1 }
  let _ = thread::start(fn() { k() }) // no
  n = 2
}

fn nested_two_deep() -> Unit {
  let own = [1]
  let taken = move own
  total.store(taken.length())
  let a = [1]
  let j = fn() { a.push(1) }
  let k = fn() { j() }
  let _ = thread::start(fn() { k() }) // no
}

fn nested_replaced() -> Unit {
  let own = [1]
  let taken = move own
  total.store(taken.length())
  let a = [1]
  let mut k = fn() { () }
  if a.length() > 0 { k = fn() { a.push(1) } }
  let _ = thread::start(fn() { k() }) // no
}

fn tl_captured_local() -> Unit {
  let a = tl_buf
  let _ = thread::start(fn() { a.push(1) }) // no
}

fn tl_from_call() -> Unit {
  let _ = thread::start(tl_make_clo()) // no
}

fn tl_into_mutex() -> Unit {
  let m = Mutex::new([0])
  let _ = thread::start(fn() { m.set(tl_buf) }) // no
}

fn go_submit(p : thread::Pool, move f : () -> Unit) -> Unit {
  let _ = p.submit(f)
}

fn go_submit_blocking(p : thread::Pool, move f : () -> Unit) -> Unit {
  let _ = p.submit_blocking(f)
}

fn pool_submit_array(p : thread::Pool) -> Unit {
  let a = [1]
  let _ = p.submit(fn() { a.push(1) }) // no
}

fn pool_blocking_array(p : thread::Pool) -> Unit {
  let a = [1]
  let _ = p.submit_blocking(fn() { a.push(1) }) // no
}

fn pool_submit_map(p : thread::Pool) -> Unit {
  let m : Map[String, Int] = Map::new()
  let _ = p.submit(fn() { m.set("a", 1) }) // no
}

fn pool_blocking_map(p : thread::Pool) -> Unit {
  let m : Map[String, Int] = Map::new()
  let _ = p.submit_blocking(fn() { m.set("a", 1) }) // no
}

fn pool_submit_closure_with_array(p : thread::Pool) -> Unit {
  let a = [1]
  let add = fn() { a.push(1) }
  let _ = p.submit(fn() { add() }) // no
}

fn pool_blocking_closure_with_array(p : thread::Pool) -> Unit {
  let a = [1]
  let add = fn() { a.push(1) }
  let _ = p.submit_blocking(fn() { add() }) // no
}

fn pool_submit_global(p : thread::Pool) -> Unit {
  let _ = p.submit(fn() { hits.push(1) }) // no
}

fn pool_blocking_global(p : thread::Pool) -> Unit {
  let _ = p.submit_blocking(fn() { hits.push(1) }) // no
}

fn pool_submit_global_via_fn(p : thread::Pool) -> Unit {
  let _ = p.submit(fn() { twice() }) // no
}

fn pool_blocking_global_via_package(p : thread::Pool) -> Unit {
  let _ = p.submit_blocking(fn() { dep::touch() }) // no
}

fn pool_submit_named_fn(p : thread::Pool) -> Unit {
  let _ = p.submit(work) // no
}

fn pool_blocking_named_fn_of_package(p : thread::Pool) -> Unit {
  let _ = p.submit_blocking(dep::touch) // no
}

fn pool_submit_local_with_array(p : thread::Pool) -> Unit {
  let a = [1]
  let f = fn() { a.push(1) }
  let _ = p.submit(f) // no
}

fn pool_blocking_local_with_global(p : thread::Pool) -> Unit {
  let f = fn() { hits.push(1) }
  let _ = p.submit_blocking(f) // no
}

fn pool_wrapper_array(p : thread::Pool) -> Unit {
  let a = [1]
  go_submit(p, fn() { a.push(1) }) // no
}

fn pool_blocking_wrapper_global(p : thread::Pool) -> Unit {
  go_submit_blocking(p, fn() { hits.push(1) }) // no
}

fn pool_submit_tl_captured_local(p : thread::Pool) -> Unit {
  let a = tl_buf
  let _ = p.submit(fn() { a.push(1) }) // no
}

fn pool_blocking_tl_from_call(p : thread::Pool) -> Unit {
  let _ = p.submit_blocking(tl_make_clo()) // no
}

fn pool_submit_tl_into_mutex(p : thread::Pool) -> Unit {
  let m = Mutex::new([0])
  let _ = p.submit(fn() { m.set(tl_buf) }) // no
}

fn pool_parallel_for_array(p : thread::Pool) -> Unit {
  let a = [1]
  p.parallel_for(4, fn(i) { a.push(i) }) // no
}

fn pool_parallel_chunks_array(p : thread::Pool) -> Unit {
  let a = [1]
  p.parallel_chunks(4, fn(s, e) { a.push(e - s) }) // no
}

fn pool_parallel_for_global(p : thread::Pool) -> Unit {
  p.parallel_for(4, fn(_i) { hits.push(1) }) // no
}

fn pool_parallel_chunks_tl(p : thread::Pool) -> Unit {
  let a = tl_buf
  p.parallel_chunks(4, fn(s, e) { a.push(e - s) }) // no
}

pub fn main(world : World) -> Int {
  allowed(world)
  0
}
EOF
_rc=0
"$PIONC" check --json "$REJECT" >"$TMP_DIR/reject.json" || _rc=$?
[ "$_rc" != 0 ] || fail "reject/: accepted"
tr '{' '\n' <"$TMP_DIR/reject.json" | sed -n 's/.*"line":\([0-9]*\),.*"code":"\([A-Z_]*\)".*/\1 \2/p' | sort -u >"$TMP_DIR/got"
grep -n '// no' "$REJECT/main.pion" | sed -n 's/^\([0-9]*\):.*) \/\/ no$/\1 E_NOT_SEND/p' | sort -u >"$TMP_DIR/want"
[ -s "$TMP_DIR/want" ] && cmp -s "$TMP_DIR/want" "$TMP_DIR/got" ||
  fail "reject/main.pion: lines reported (>) are not those marked (<): $(diff "$TMP_DIR/want" "$TMP_DIR/got")"

PRIV="$TMP_DIR/priv"
mkdir -p "$PRIV"
cat > "$PRIV/pion.toml" <<EOF
[package]
name = "thread_priv"
version = "0.1.0"

[dependencies]
thread = { path = "$THREAD_TOML_PATH" }
EOF
cat > "$PRIV/main.pion" <<'EOF'
// Every line marked `// priv` touches a private field of `thread::Thread`
// from outside `std/thread`: `pionc check` must report E_PRIVATE_FIELD on
// each of them and nothing else (run_e2e.sh compares the lines).

import "thread"

fn ok_api(t : thread::Thread) -> Unit {
  t.join()
  t.detach()
}

fn priv_read_sys(t : thread::Thread) -> Unit {
  let _ = t.sys // priv
}

fn priv_write_sys(t : thread::Thread) -> Unit {
  t.sys.set(4096L) // priv
}

fn priv_read_joining(t : thread::Thread) -> Unit {
  let _ = t.joining // priv
}

fn priv_lock_joining(t : thread::Thread) -> Unit {
  t.joining.with_lock(fn(_) { () }) // priv
}

fn priv_read_running(t : thread::Thread) -> Unit {
  let _ = t.running // priv
}

fn priv_write_running(t : thread::Thread) -> Unit {
  t.running.set(0L) // priv
}

fn priv_construct() -> thread::Thread {
  thread::Thread::{ sys: Mutex::new(0L), joining: Mutex::new(()), running: Mutex::new(0L) } // priv
}

fn priv_spread(t : thread::Thread) -> thread::Thread {
  thread::Thread::{ ..t } // priv
}

pub fn main() -> Int {
  match thread::start(fn() { () }) {
    Ok(t) => ok_api(t)
    Err(_) => ()
  }
  0
}
EOF
_rc=0
"$PIONC" check --json "$PRIV" >"$TMP_DIR/priv.json" || _rc=$?
[ "$_rc" != 0 ] || fail "priv/: accepted"
tr '{' '\n' <"$TMP_DIR/priv.json" | sed -n 's/.*"line":\([0-9]*\),.*"code":"\([A-Z_]*\)".*/\1 \2/p' | sort -u >"$TMP_DIR/priv_got"
grep -n '// priv' "$PRIV/main.pion" | sed -n 's/^\([0-9]*\):.* \/\/ priv$/\1 E_PRIVATE_FIELD/p' | sort -u >"$TMP_DIR/priv_want"
[ -s "$TMP_DIR/priv_want" ] && cmp -s "$TMP_DIR/priv_want" "$TMP_DIR/priv_got" ||
  fail "priv/main.pion: lines reported (>) are not those marked (<): $(diff "$TMP_DIR/priv_want" "$TMP_DIR/priv_got")"

}

case "$OS" in
  MINGW* | MSYS* | CYGWIN*)
    run_host_tests
    run_check_tests
    echo "=== [6/6] skipped: no CPU profile on $OS; no sanitizers either ==="
    echo "std/thread e2e ok"
    exit 0
    ;;
esac

# prof <what> <tag>: both work side by side in a function they call, so the C function
# every such thread begins in and `main` are only seen as callers.
prof() {
  _p="$TMP_DIR/cpu_$2.json"
  (
    unset PION_RT_LIB
    "$PIONC" run --profile=cpu --json --profile-out "$_p" "$E2E_DIR/prof" >/dev/null 2>&1
  ) || fail "run --profile=cpu, $1"
  grep -q '"name": *"thread_main"' "$_p" || fail "the CPU profile has no callers in a thread, $1"
  grep -q '"name": *"main"' "$_p" || fail "the CPU profile has no callers in main, $1"
}
LSAN=0
if [ "$OS" = Linux ]; then LSAN=1; fi
export ASAN_OPTIONS="halt_on_error=1:detect_leaks=$LSAN" TSAN_OPTIONS="halt_on_error=1"
# san <address|thread> <prebuilt runtime or "">: 1 when the toolchain has none.
san() {
  _lib="$TMP_DIR/libpionrt_$1.a"
  _rc=0
  if [ -n "$2" ] && [ -s "$2" ] && { [ ! -f "$2.cc" ] || [ "$(cat "$2.cc")" = "$CC_BIN" ]; }; then
    cp "$2" "$_lib"
  else
    CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" "$1" "$_lib" || _rc=$?
  fi
  if [ "$_rc" = 77 ]; then
    [ "${PION_REQUIRE_SANITIZERS:-0}" != 1 ] || fail "-fsanitize=$1 is required but unavailable"
    echo "NOTE: no -fsanitize=$1 toolchain; skipped"
    return 1
  fi
  [ "$_rc" = 0 ] || fail "san-rt.sh $1 (exit $_rc)"
  link "$1" "$_lib" "-fsanitize=$1" -fno-omit-frame-pointer
  modes "$1" 20000 50
  pool_link "$1" "$_lib" "-fsanitize=$1" -fno-omit-frame-pointer
  pool_modes "$1" 22 40
}

# Start TSan alone immediately (often builds libpionrt_thread.a from scratch) alongside
# host/pool/panics/ulimit/stress, Send/private checks, CPU profile, and ASan/LSan.
# All outputs and temp files are disjoint; ulimit -v stays confined to lane 1.
(
  echo "=== [6/6a] TSan ==="
  san thread "${PION_RT_TSAN_LIB:-${PION_TSAN_RT_LIB:-}}" || true
) > "$TMP_DIR/lane_tsan.log" 2>&1 &
_lane_tsan=$!
(
  run_host_tests
  run_check_tests
  echo "=== [6/6b] CPU profile, ASan ==="
  prof "started in main" main
  # The main thread is in multi-threaded mode before the profiler starts.
  PROF_EARLY=1 prof "switched by a constructor" early
  if san address "${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}" && [ "$LSAN" = 1 ]; then
    _rc=0
    _out=$("$TMP_DIR/address.exe" dropped 10 2>&1) || _rc=$?
    case "$_rc:$_out" in
      0:*) fail "threads neither joined nor detached went unreported" ;;
      *"detected memory leaks"*pion_thread_start*) ;;
      *) fail "dropped: exit $_rc: $_out" ;;
    esac
  fi
) > "$TMP_DIR/lane_main.log" 2>&1 &
_lane_main=$!
_lanes_rc=0
wait "$_lane_main" || _lanes_rc=1
wait "$_lane_tsan" || _lanes_rc=1
cat "$TMP_DIR/lane_main.log" "$TMP_DIR/lane_tsan.log"
[ "$_lanes_rc" = 0 ] || exit 1

echo "std/thread e2e ok"
