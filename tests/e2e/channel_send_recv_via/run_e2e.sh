#!/bin/sh
# End-to-end tests for native-only `Channel::send_via` / `Channel::recv_via`
# with real C callbacks: scalars (UInt64/Int64/Int), RC payloads (String/Array),
# full 64-bit error codes (0, -7, 42, 1<<32), poison-filled out slot on non-zero
# return (never read or RC-dropped), failure-then-retry, cross-package externs
# and generic Io::put/Io::take wrappers, across dev, --release, and ASan, plus
# clean Wasm32 E_UNSUPPORTED_TARGET rejection.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

WS="$TMP_DIR/ws"
CAS="$TMP_DIR/cas"
mkdir -p "$WS/vialib/src" "$WS/vialib/csrc" "$WS/app/src" "$CAS"

cat > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["vialib", "app"]
EOF

cat > "$WS/vialib/csrc/via_ops.c" <<'EOF'
#include <pthread.h>
#include <stdint.h>
#include <stddef.h>

extern void pion_rc_inc(void *p);
extern void pion_rc_dec(void *p);

static pthread_mutex_t g_bm_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_bm_cv = PTHREAD_COND_INITIALIZER;
static int64_t g_bm_buf[16];
static int g_bm_head, g_bm_count;

int64_t via_c_bsend(int64_t ctx, void *ch, int64_t v) {
  (void)ch;
  pthread_mutex_lock(&g_bm_mu);
  if (ctx & 1) pion_rc_inc((void *)v);
  g_bm_buf[(g_bm_head + g_bm_count++) % 16] = v;
  pthread_cond_signal(&g_bm_cv);
  pthread_mutex_unlock(&g_bm_mu);
  return 0;
}

int64_t via_c_brecv(int64_t ctx, void *ch, int64_t *out) {
  (void)ctx;
  (void)ch;
  pthread_mutex_lock(&g_bm_mu);
  while (g_bm_count == 0) pthread_cond_wait(&g_bm_cv, &g_bm_mu);
  *out = g_bm_buf[g_bm_head];
  g_bm_head = (g_bm_head + 1) % 16;
  g_bm_count--;
  pthread_mutex_unlock(&g_bm_mu);
  return 0;
}

int64_t via_c_echo(int64_t ctx, void *ch, int64_t v) {
  (void)ch;
  return ctx * 100 + v;
}

int64_t via_c_fail(int64_t ctx, void *ch, int64_t *out) {
  (void)ctx;
  (void)ch;
  *out = (int64_t)0xDEADBEEFDEADBEEFULL;
  return -7;
}

#define CAP 16
typedef struct {
  int64_t buf[CAP];
  int head;
  int tail;
  int count;
  int is_obj;
  int64_t force_rc;
} via_q;

static via_q g_qs[4];

void via_reset(int32_t idx, int32_t is_obj) {
  via_q *q = &g_qs[idx];
  q->head = q->tail = q->count = 0;
  q->is_obj = is_obj;
  q->force_rc = 0;
}

void via_set_force_rc(int32_t idx, int64_t rc) {
  g_qs[idx].force_rc = rc;
}

int64_t via_c_send(int64_t ctx, void *ch, int64_t v) {
  (void)ch;
  via_q *q = &g_qs[ctx];
  if (q->force_rc != 0) return q->force_rc;
  if (q->count >= CAP) return 42;
  if (q->is_obj) pion_rc_inc((void *)v);
  q->buf[q->tail] = v;
  q->tail = (q->tail + 1) % CAP;
  q->count++;
  return 0;
}

int64_t via_c_recv(int64_t ctx, void *ch, int64_t *out) {
  (void)ch;
  via_q *q = &g_qs[ctx];
  if (q->force_rc != 0) {
    /* Poison *out on error only in poison mode (ctx == 3 keeps *out untouched). */
    if (ctx != 3) *out = (int64_t)0xDEADBEEFDEADBEEFULL;
    return q->force_rc;
  }
  if (q->count <= 0) {
    if (ctx != 3) *out = (int64_t)0xDEADBEEFDEADBEEFULL;
    return -7;
  }
  *out = q->buf[q->head];
  q->head = (q->head + 1) % CAP;
  q->count--;
  return 0;
}

int64_t via_c_recv_uninit(int64_t ctx, void *ch, int64_t *out) {
  (void)ctx;
  (void)ch;
  (void)out;
  return (1LL << 32);
}
EOF

cat > "$WS/vialib/pion.toml" <<'EOF'
[package]
name = "vialib"
version = "0.1.0"

[link]
c_sources = ["csrc/via_ops.c"]
EOF

cat > "$WS/vialib/src/lib.pion" <<'EOF'
pub extern "C" fn via_reset(idx : Int, is_obj : Int) -> Unit = "via_reset"
pub extern "C" fn via_set_force_rc(idx : Int, rc : Int64) -> Unit = "via_set_force_rc"
pub extern "C" fn ext_send(ctx : Int64, ch : Ptr, v : Int64) -> Int64 = "via_c_send"
pub extern "C" fn ext_recv(ctx : Int64, ch : Ptr, out : Ptr) -> Int64 = "via_c_recv"
pub extern "C" fn ext_recv_uninit(ctx : Int64, ch : Ptr, out : Ptr) -> Int64 = "via_c_recv_uninit"
pub extern "C" fn ext_bsend(ctx : Int64, ch : Ptr, v : Int64) -> Int64 = "via_c_bsend"
pub extern "C" fn ext_brecv(ctx : Int64, ch : Ptr, out : Ptr) -> Int64 = "via_c_brecv"
pub extern "C" fn ext_echo(ctx : Int64, ch : Ptr, v : Int64) -> Int64 = "via_c_echo"
pub extern "C" fn ext_fail(ctx : Int64, ch : Ptr, out : Ptr) -> Int64 = "via_c_fail"

pub struct Io { raw : Int64 }

pub fn Io::put_more[T : Send](self : Io, _ch : Channel[T], _v : T, ms : Int64) -> Result[Unit, Int64] {
  if ms == 0L { Ok(()) } else { Err(ms) }
}

pub fn Io::take_more[T : Send](self : Io, _ch : Channel[T], ms : Int64) -> Result[Option[T], Int64] {
  if ms == 0L { Ok(None) } else { Err(ms) }
}

pub fn Io::put[T : Send](self : Io, ch : Channel[T], v : T) -> Result[Unit, Int64] {
  let ms = unsafe { ch.send_via(c_fn_ptr(ext_send), self.raw, v) }
  if ms != 0L { self.put_more(ch, v, ms) } else { Ok(()) }
}

pub fn Io::take[T : Send](self : Io, ch : Channel[T]) -> Result[Option[T], Int64] {
  match unsafe { ch.recv_via(c_fn_ptr(ext_recv), self.raw) } {
    Ok(v) => Ok(Some(v))
    Err(ms) => self.take_more(ch, ms)
  }
}
EOF

cat > "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
vialib = { path = "../vialib" }
EOF

cat > "$WS/app/src/main.pion" <<'EOF'
import "vialib"

fn check(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic("FAIL: " + msg)
  }
}

fn recv_wide_u64(ch : Channel[UInt64], ctx : Int64) -> Result[Option[UInt64], Int64] {
  match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv), ctx) } {
    Ok(v) => Ok(Some(v))
    Err(rc) => Err(rc)
  }
}

fn recv_uninit_str(ch : Channel[String]) -> Int64 {
  match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv_uninit), 0L) } {
    Ok(s) => s.length().to_int64()
    Err(rc) => rc
  }
}

fn describe_err(r : Result[UInt64, Int64], ms : Int64) -> Result[Option[UInt64], Int64] {
  match r {
    Ok(v) => Ok(Some(v))
    Err(e) => Err(e * 10L + ms)
  }
}

fn recv_err_uses_r(ch : Channel[UInt64]) -> Result[Option[UInt64], Int64] {
  let r = unsafe { ch.recv_via(c_fn_ptr(vialib::ext_fail), 0L) }
  match r {
    Ok(v) => Ok(Some(v))
    Err(ms) => describe_err(r, ms)
  }
}

fn show_opt(r : Result[Option[UInt64], Int64]) -> String {
  match r {
    Ok(Some(v)) => v.to_string()
    Ok(None) => "none"
    Err(e) => "err " + e.to_string()
  }
}

trait ViaSource {
  fn next(self : Self) -> Result[Option[UInt64], Int64]
}

struct ViaPort { ch : Channel[UInt64] }

impl ViaSource for ViaPort {
  fn next(self : ViaPort) -> Result[Option[UInt64], Int64] {
    match unsafe { self.ch.recv_via(c_fn_ptr(vialib::ext_fail), 0L) } {
      Ok(v) => Ok(Some(v))
      Err(ms) => if ms == -7L { Ok(None) } else { Err(ms) }
    }
  }
}

pub fn main(w : World) -> Int {
  unsafe { vialib::via_reset(0, 0) }
  unsafe { vialib::via_reset(1, 1) }
  unsafe { vialib::via_reset(2, 1) }
  unsafe { vialib::via_reset(3, 0) }

  // 1. UInt64 high-bit roundtrip + empty (-7) + wide 1<<32 error code preservation
  let cu : Channel[UInt64] = Channel::new(4)
  let big : UInt64 = 0xFEDCBA9876543210UL
  check(unsafe { cu.send_via(c_fn_ptr(vialib::ext_send), 0L, big) } == 0L, "send u64")
  let ru = unsafe { cu.recv_via(c_fn_ptr(vialib::ext_recv), 0L) }
  check(match ru { Ok(v) => v == big; Err(_) => false }, "recv u64")
  let re = unsafe { cu.recv_via(c_fn_ptr(vialib::ext_recv), 0L) }
  check(match re { Ok(_) => false; Err(rc) => rc == -7L }, "recv empty -7")
  unsafe { vialib::via_set_force_rc(0, 4294967296L) }
  let rw = recv_wide_u64(cu, 0L)
  check(match rw { Err(rc) => rc == 4294967296L; _ => false }, "recv wide 1<<32")
  check(unsafe { cu.send_via(c_fn_ptr(vialib::ext_send), 0L, 11UL) } == 4294967296L, "send 1<<32")
  unsafe { vialib::via_set_force_rc(0, 0L) }
  check(match recv_wide_u64(cu, 0L) { Err(rc) => rc == -7L; _ => false }, "wide empty -7")
  // Uninitialized slot path (ctx 3 never writes *out)
  check(match unsafe { cu.recv_via(c_fn_ptr(vialib::ext_recv), 3L) } { Err(rc) => rc == -7L; _ => false }, "uninit -7")
  check(match unsafe { cu.recv_via(c_fn_ptr(vialib::ext_recv_uninit), 0L) } { Err(rc) => rc == 4294967296L; _ => false }, "uninit 1<<32")

  // 2. Int64 negative & Int
  let ci64 : Channel[Int64] = Channel::new(4)
  check(unsafe { ci64.send_via(c_fn_ptr(vialib::ext_send), 0L, -123456789012345L) } == 0L, "send i64")
  check(match unsafe { ci64.recv_via(c_fn_ptr(vialib::ext_recv), 0L) } { Ok(v) => v == -123456789012345L; _ => false }, "recv i64")
  let ci : Channel[Int] = Channel::new(4)
  check(unsafe { ci.send_via(c_fn_ptr(vialib::ext_send), 0L, -9) } == 0L, "send int")
  check(match unsafe { ci.recv_via(c_fn_ptr(vialib::ext_recv), 0L) } { Ok(v) => v == -9; _ => false }, "recv int")

  // 3. RC String: poison on error + uninit slot + fail-then-retry + heap-allocated roundtrip
  let cs : Channel[String] = Channel::new(4)
  check(recv_uninit_str(cs) == 4294967296L, "str uninit 1<<32")
  check(match unsafe { cs.recv_via(c_fn_ptr(vialib::ext_recv), 1L) } { Err(rc) => rc == -7L; _ => false }, "str poison -7")
  let retry_s = "retry-" + 99.to_string() + "-payload"
  unsafe { vialib::via_set_force_rc(1, 42L) }
  check(unsafe { cs.send_via(c_fn_ptr(vialib::ext_send), 1L, retry_s) } == 42L, "str fail 42")
  check(retry_s == "retry-99-payload", "str intact after fail")
  unsafe { vialib::via_set_force_rc(1, 0L) }
  check(unsafe { cs.send_via(c_fn_ptr(vialib::ext_send), 1L, retry_s) } == 0L, "str retry ok")
  check(match unsafe { cs.recv_via(c_fn_ptr(vialib::ext_recv), 1L) } { Ok(got) => got == "retry-99-payload"; Err(_) => false }, "str retry recv")
  let mut k = 0
  while k < 8 {
    let s = "hello-" + k.to_string() + "-world"
    check(unsafe { cs.send_via(c_fn_ptr(vialib::ext_send), 1L, s) } == 0L, "send str")
    let r = unsafe { cs.recv_via(c_fn_ptr(vialib::ext_recv), 1L) }
    check(match r { Ok(got) => got == "hello-" + k.to_string() + "-world"; Err(_) => false }, "recv str")
    k = k + 1
  }

  // 4. RC Array[Int]: fail preserves local, retry succeeds
  let ca : Channel[Array[Int]] = Channel::new(4)
  let arr : Array[Int] = [10, 20, 30]
  unsafe { vialib::via_set_force_rc(2, 42L) }
  check(unsafe { ca.send_via(c_fn_ptr(vialib::ext_send), 2L, move arr) } == 42L, "arr fail 42")
  unsafe { vialib::via_set_force_rc(2, 0L) }
  let arr2 : Array[Int] = [100, 200, 300]
  check(unsafe { ca.send_via(c_fn_ptr(vialib::ext_send), 2L, move arr2) } == 0L, "arr retry ok")
  let ra = unsafe { ca.recv_via(c_fn_ptr(vialib::ext_recv), 2L) }
  check(match ra { Ok(xs) => xs.length() == 3 && xs[0] == 100 && xs[2] == 300; Err(_) => false }, "arr recv")
  check(match unsafe { ca.recv_via(c_fn_ptr(vialib::ext_recv), 2L) } { Err(rc) => rc == -7L; _ => false }, "arr poison -7")

  // 5. Cross-package generic Io::put / Io::take loop (inlined in --release)
  let io = vialib::Io::{ raw: 0L }
  let mut acc = 0UL
  let mut i = 0
  while i < 12 {
    check(io.put(cu, i.to_int64().to_uint64() * 3UL) is Ok(_), "io.put")
    match io.take(cu) {
      Ok(Some(v)) => acc = acc + v
      _ => check(false, "io.take")
    }
    i = i + 1
  }
  check(acc == 198UL, "io acc")
  check(match io.take(cu) { Err(rc) => rc == -7L; _ => false }, "io.take empty -7")

  // 6. R2 regressions: two-thread String deep-freeze handoff, Err arm reading r,
  //    closure & self-trait-method tail match, if/match args.
  let cs2 : Channel[String] = Channel::new(4)
  let done : Channel[Int] = Channel::new(4)
  scope(w, fn(s : Scope) {
    spawn(s, fn() {
      match unsafe { cs2.recv_via(c_fn_ptr(vialib::ext_brecv), 1L) } {
        Ok(msg) => { let _ = done.send(msg.length()) }
        Err(_) => { let _ = done.send(-1) }
      }
    })
    let msg = "heap-" + 12345.to_string() + "-payload"
    check(unsafe { cs2.send_via(c_fn_ptr(vialib::ext_bsend), 1L, msg) } == 0L, "2t send str")
    check(done.recv().unwrap_or(-2) == 18, "2t recv str len 18")
  })
  check(match recv_err_uses_r(cu) { Err(e) => e == -77L; _ => false }, "err arm reads r")
  let clo_tail = fn() -> Result[Option[UInt64], Int64] {
    match unsafe { cu.recv_via(c_fn_ptr(vialib::ext_fail), 0L) } {
      Ok(v) => Ok(Some(v))
      Err(ms) => if ms == -7L { Ok(None) } else { Err(ms) }
    }
  }
  check(show_opt(clo_tail()) == "none", "closure tail")
  let port = ViaPort::{ ch: cu }
  check(show_opt(port.next()) == "none", "trait method tail")
  let nlen = 12345.to_string().length()
  let ctx_m = match nlen { 0 => 2L; _ => 3L }
  check(unsafe { ci64.send_via(c_fn_ptr(vialib::ext_echo), ctx_m, if nlen > 99 { 1L } else { 7L }) } == 307L, "if/match args")
  0
}
EOF

# Dev
PION_CACHE_DIR="$CAS/dev" "$PIONC" build -o "$TMP_DIR/app_dev" "$WS/app"
"$TMP_DIR/app_dev"
echo "[PASS] channel_send_recv_via dev"

# Release
PION_CACHE_DIR="$CAS/rel" "$PIONC" build --release -o "$TMP_DIR/app_rel" "$WS/app"
"$TMP_DIR/app_rel"
echo "[PASS] channel_send_recv_via release"

# ASan (with free_fill_byte=221)
ASAN_RT="${PION_ASAN_RT_LIB:-$ROOT_DIR/out/libpionrt_asan.a}"
if [ -f "$ASAN_RT" ]; then
  CC_BIN="${CC:-cc}"
  cat > "$TMP_DIR/cc-asan" <<WRAP
#!/bin/sh
exec "$CC_BIN" -fsanitize=address -fno-omit-frame-pointer "\$@"
WRAP
  chmod +x "$TMP_DIR/cc-asan"
  CC="$TMP_DIR/cc-asan" PION_CACHE_DIR="$CAS/asan" PION_RT_LIB="$ASAN_RT" "$PIONC" build --release -o "$TMP_DIR/app_asan" "$WS/app"
  if [ "$(uname -s)" = "Darwin" ]; then
    ASAN_OPTS="detect_leaks=0:halt_on_error=1:max_free_fill_size=65536:free_fill_byte=221:symbolize=0"
  else
    ASAN_OPTS="detect_leaks=1:halt_on_error=1:max_free_fill_size=65536:free_fill_byte=221"
  fi
  ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/app_asan"
  echo "[PASS] channel_send_recv_via asan"
else
  echo "[SKIP] channel_send_recv_via asan (no $ASAN_RT)"
fi

# Wasm32 clean compile-time rejection
WASM_ERR="$TMP_DIR/wasm.err"
if PION_CACHE_DIR="$CAS/wasm" "$PIONC" build --target wasm32 -o "$TMP_DIR/app.wasm" "$WS/app" 2>"$WASM_ERR"; then
  echo "FAIL: wasm32 build unexpectedly succeeded" >&2
  exit 1
fi
grep -q "E_UNSUPPORTED_TARGET" "$WASM_ERR" || { echo "FAIL: missing E_UNSUPPORTED_TARGET:" >&2; cat "$WASM_ERR" >&2; exit 1; }
echo "[PASS] channel_send_recv_via wasm32 rejected"
