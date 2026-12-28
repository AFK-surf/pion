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
static pthread_cond_t g_bm_space = PTHREAD_COND_INITIALIZER;
static int64_t g_bm_buf[64];
static int g_bm_head, g_bm_count;

int64_t via_c_bsend(int64_t ctx, void *ch, int64_t v) {
  (void)ch;
  pthread_mutex_lock(&g_bm_mu);
  while (g_bm_count == 64) pthread_cond_wait(&g_bm_space, &g_bm_mu);
  if (ctx & 1) pion_rc_inc((void *)v);
  g_bm_buf[(g_bm_head + g_bm_count++) % 64] = v;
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
  g_bm_head = (g_bm_head + 1) % 64;
  g_bm_count--;
  pthread_cond_signal(&g_bm_space);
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

/* C gives the channel back to Pion before it returns. */
extern int32_t via_seen(void *ch);
int64_t via_c_pass(int64_t ctx, void *ch, int64_t *out) {
  (void)ctx;
  (void)out;
  return 100 + via_seen(ch);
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
pub extern "C" fn ext_pass(ctx : Int64, ch : Ptr, out : Ptr) -> Int64 = "via_c_pass"
pub let PASSED : Channel[Mutex[Int]] = Channel::new(1)
extern "C" fn via_seen(ch : Channel[Mutex[Int]]) -> Int = "via_seen" { if physical_equal(ch, PASSED) { 7 } else { 0 } }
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

val struct Small4 {
  a : Byte
  b : Byte
}

fn recv_small4_ret(ch : Channel[Small4], ctx : Int64) -> Result[Option[Small4], Int64] {
  match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv), ctx) } {
    Ok(v) => Ok(Some(v))
    Err(ms) => if ms == -7L { Ok(None) } else { Err(ms) }
  }
}

enum Color {
  Red
  Green
  Blue
}

enum MsgKind {
  Empty
  Ping
  Data(Int)
}

fn recv_str_ret(ch : Channel[String], ctx : Int64) -> Result[Option[String], String] {
  match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv), ctx) } {
    Ok(s) => Ok(Some(s))
    Err(ms) => if ms == -7L { Ok(None) } else { Err("str-err-" + ms.to_string()) }
  }
}

fn recv_int_ret(ch : Channel[Int], ctx : Int64) -> Result[Option[Int], String] {
  match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv), ctx) } {
    Ok(v) => Ok(Some(v))
    Err(ms) => if ms == -7L { Ok(None) } else { Err("int-err-" + ms.to_string()) }
  }
}

fn recv_str_inline_err(ch : Channel[String], ctx : Int64) -> Int {
  let r : Result[Option[String], String] = match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv), ctx) } {
    Ok(s) => Ok(Some(s))
    Err(ms) => if ms == -7L { Ok(None) } else { Err("inline-err-" + ms.to_string()) }
  }
  match r {
    Ok(Some(s)) => s.length()
    Ok(None) => -100
    Err(e) => e.length()
  }
}

fn recv_int_inline_err(ch : Channel[Int], ctx : Int64) -> Int {
  let r : Result[Option[Int], String] = match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv), ctx) } {
    Ok(v) => Ok(Some(v))
    Err(ms) => if ms == -7L { Ok(None) } else { Err("ierr-" + ms.to_string()) }
  }
  match r {
    Ok(Some(v)) => v
    Ok(None) => -100
    Err(e) => e.length()
  }
}

fn recv_str_take_ret(io : vialib::Io, ch : Channel[String]) -> Result[Option[String], Int64] {
  io.take(ch)
}

fn recv_bool_ret(ch : Channel[Bool], ctx : Int64) -> Result[Option[Bool], Int64] {
  match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv), ctx) } {
    Ok(v) => Ok(Some(v))
    Err(ms) => if ms == -7L { Ok(None) } else { Err(ms) }
  }
}

fn recv_float_ret(ch : Channel[Float], ctx : Int64) -> Result[Option[Float], Int64] {
  match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv), ctx) } {
    Ok(v) => Ok(Some(v))
    Err(ms) => if ms == -7L { Ok(None) } else { Err(ms) }
  }
}

fn recv_uint_ret(ch : Channel[UInt], ctx : Int64) -> Result[Option[UInt], Int64] {
  match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv), ctx) } {
    Ok(v) => Ok(Some(v))
    Err(ms) => if ms == -7L { Ok(None) } else { Err(ms) }
  }
}

fn recv_byte_ret(ch : Channel[Byte], ctx : Int64) -> Result[Option[Byte], Int64] {
  match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv), ctx) } {
    Ok(v) => Ok(Some(v))
    Err(ms) => if ms == -7L { Ok(None) } else { Err(ms) }
  }
}

fn recv_i8_ret(ch : Channel[Int8], ctx : Int64) -> Result[Option[Int8], Int64] {
  match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv), ctx) } {
    Ok(v) => Ok(Some(v))
    Err(ms) => if ms == -7L { Ok(None) } else { Err(ms) }
  }
}

fn recv_char_ret(ch : Channel[Char], ctx : Int64) -> Result[Option[Char], Int64] {
  match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv), ctx) } {
    Ok(v) => Ok(Some(v))
    Err(ms) => if ms == -7L { Ok(None) } else { Err(ms) }
  }
}

fn recv_kind_ret(ch : Channel[MsgKind], ctx : Int64) -> Result[Option[MsgKind], Int64] {
  match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv), ctx) } {
    Ok(v) => Ok(Some(v))
    Err(ms) => if ms == -7L { Ok(None) } else { Err(ms) }
  }
}

fn recv_color_ret(ch : Channel[Color], ctx : Int64) -> Result[Option[Color], Int64] {
  match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_recv), ctx) } {
    Ok(v) => Ok(Some(v))
    Err(ms) => if ms == -7L { Ok(None) } else { Err(ms) }
  }
}

fn take_str_mt(ch : Channel[String]) -> Result[Option[String], Int64] {
  match unsafe { ch.recv_via(c_fn_ptr(vialib::ext_brecv), 1L) } {
    Ok(s) => Ok(Some(s))
    Err(ms) => Err(ms)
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

  check(match unsafe { vialib::PASSED.recv_via(c_fn_ptr(vialib::ext_pass), 0L) } { Err(rc) => rc == 107L; _ => false }, "channel passed back")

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

  // 7. 1-word Option[T] fusion: String (null-niche, RC), Int/UInt/Bool/Byte/Int8/Char/Float (packed),
  //    RC Err(String), non-niche non-unit enum, unit enum fallback, inline loops, borrow->owned push.
  unsafe { vialib::via_reset(0, 0) }
  unsafe { vialib::via_reset(1, 1) }
  let io_s = vialib::Io::{ raw: 1L }
  let saved_s : Array[String] = []
  let mut s_i = 0
  while s_i < 16 {
    let payload = "fused-" + s_i.to_string() + "-msg"
    check(io_s.put(cs, payload) is Ok(_), "fused put str")
    s_i = s_i + 1
  }
  let mut s_acc = 0
  let mut s_cnt = 0
  while s_cnt < 16 && io_s.take(cs) is Ok(Some(got)) {
    s_acc = s_acc + got.length()
    if s_cnt % 4 == 0 { saved_s.push(got) }
    s_cnt = s_cnt + 1
  }
  check(s_cnt == 16 && s_acc > 160 && saved_s.length() == 4, "fused str loop")
  check(saved_s[0] == "fused-0-msg" && saved_s[3] == "fused-12-msg", "fused str saved")
  check(match recv_str_take_ret(io_s, cs) { Err(rc) => rc == -7L; _ => false }, "fused str take_ret -7")
  check(match recv_str_ret(cs, 1L) { Ok(None) => true; _ => false }, "str ret Ok(None)")
  unsafe { vialib::via_set_force_rc(1, 42L) }
  check(match recv_str_ret(cs, 1L) { Err(e) => e == "str-err-42"; _ => false }, "str ret Err(String)")
  check(recv_str_inline_err(cs, 1L) == 13, "str inline Err(String)")
  unsafe { vialib::via_set_force_rc(1, 0L) }
  check(recv_str_inline_err(cs, 1L) == -100, "str inline Ok(None)")
  let s_one = "ret-one-" + 777.to_string()
  check(unsafe { cs.send_via(c_fn_ptr(vialib::ext_send), 1L, s_one) } == 0L, "str ret send")
  check(match recv_str_ret(cs, 1L) { Ok(Some(got)) => got == "ret-one-777"; _ => false }, "str ret Ok(Some)")
  check(unsafe { cs.send_via(c_fn_ptr(vialib::ext_send), 1L, "inl-str-" + 888.to_string()) } == 0L, "str inl send")
  check(recv_str_inline_err(cs, 1L) == 11, "str inline Ok(Some)")

  // Int (including 0, -1, INT_MIN, INT_MAX) in ret, inline, and Io::take loop
  let int_vals : Array[Int] = [0, -1, -2147483648, 2147483647, 42]
  for iv in int_vals {
    check(io.put(ci, iv) is Ok(_), "put int")
  }
  let mut iv_idx = 0
  while iv_idx < int_vals.length() && io.take(ci) is Ok(Some(gv)) {
    check(gv == int_vals[iv_idx], "fused int loop val")
    iv_idx = iv_idx + 1
  }
  check(iv_idx == int_vals.length(), "fused int loop count")
  check(match recv_int_ret(ci, 0L) { Ok(None) => true; _ => false }, "int ret Ok(None)")
  unsafe { vialib::via_set_force_rc(0, 99L) }
  check(match recv_int_ret(ci, 0L) { Err(e) => e == "int-err-99"; _ => false }, "int ret Err(String)")
  check(recv_int_inline_err(ci, 0L) == 7, "int inline Err(String)")
  unsafe { vialib::via_set_force_rc(0, 0L) }
  check(recv_int_inline_err(ci, 0L) == -100, "int inline Ok(None)")
  check(unsafe { ci.send_via(c_fn_ptr(vialib::ext_send), 0L, -2147483648) } == 0L, "int min send")
  check(match recv_int_ret(ci, 0L) { Ok(Some(v)) => v == -2147483648; _ => false }, "int min ret")
  check(unsafe { ci.send_via(c_fn_ptr(vialib::ext_send), 0L, -1) } == 0L, "int -1 send")
  check(recv_int_inline_err(ci, 0L) == -1, "int -1 inline")

  // UInt, Bool, Byte, Int8, Char, Float
  let cu32 : Channel[UInt] = Channel::new(4)
  check(unsafe { cu32.send_via(c_fn_ptr(vialib::ext_send), 0L, 4294967295U) } == 0L, "send uint max")
  check(match recv_uint_ret(cu32, 0L) { Ok(Some(v)) => v == 4294967295U; _ => false }, "recv uint max")
  let cb : Channel[Bool] = Channel::new(4)
  check(unsafe { cb.send_via(c_fn_ptr(vialib::ext_send), 0L, false) } == 0L, "send false")
  check(match recv_bool_ret(cb, 0L) { Ok(Some(false)) => true; _ => false }, "recv false")
  check(unsafe { cb.send_via(c_fn_ptr(vialib::ext_send), 0L, true) } == 0L, "send true")
  check(match recv_bool_ret(cb, 0L) { Ok(Some(true)) => true; _ => false }, "recv true")
  check(match recv_bool_ret(cb, 0L) { Ok(None) => true; _ => false }, "recv bool none")
  let cby : Channel[Byte] = Channel::new(4)
  check(unsafe { cby.send_via(c_fn_ptr(vialib::ext_send), 0L, (255).to_byte()) } == 0L, "send byte 255")
  check(match recv_byte_ret(cby, 0L) { Ok(Some(v)) => v.to_int() == 255; _ => false }, "recv byte 255")
  let ci8 : Channel[Int8] = Channel::new(4)
  check(unsafe { ci8.send_via(c_fn_ptr(vialib::ext_send), 0L, (-128).to_int8()) } == 0L, "send i8 -128")
  check(match recv_i8_ret(ci8, 0L) { Ok(Some(v)) => v.to_int() == -128; _ => false }, "recv i8 -128")
  let cch : Channel[Char] = Channel::new(4)
  check(unsafe { cch.send_via(c_fn_ptr(vialib::ext_send), 0L, 'Z') } == 0L, "send char")
  check(match recv_char_ret(cch, 0L) { Ok(Some(v)) => v == 'Z'; _ => false }, "recv char")
  let cf : Channel[Float] = Channel::new(4)
  let fval : Float = (3.25).to_float()
  check(unsafe { cf.send_via(c_fn_ptr(vialib::ext_send), 0L, fval) } == 0L, "send float")
  check(match recv_float_ret(cf, 0L) { Ok(Some(v)) => v == fval; _ => false }, "recv float")
  check(io.put(cf, (-12.5).to_float()) is Ok(_), "put float loop")
  check(match io.take(cf) { Ok(Some(v)) => v == (-12.5).to_float(); _ => false }, "take float loop")
  let cs4 : Channel[Small4] = Channel::new(4)
  check(unsafe { cs4.send_via(c_fn_ptr(vialib::ext_send), 0L, Small4::{ a: (13).to_byte(), b: (251).to_byte() }) } == 0L, "send small4")
  check(match recv_small4_ret(cs4, 0L) { Ok(Some(v)) => v.a.to_int() == 13 && v.b.to_int() == 251; _ => false }, "recv small4")
  check(match recv_small4_ret(cs4, 0L) { Ok(None) => true; _ => false }, "recv small4 none")

  // Non-niche non-unit enum (mode 0) & unit-only enum (excluded fallback)
  let ck : Channel[MsgKind] = Channel::new(4)
  check(unsafe { ck.send_via(c_fn_ptr(vialib::ext_send), 1L, MsgKind::Ping) } == 0L, "send enum unit var")
  check(match recv_kind_ret(ck, 1L) { Ok(Some(MsgKind::Ping)) => true; _ => false }, "recv enum unit var")
  check(unsafe { ck.send_via(c_fn_ptr(vialib::ext_send), 1L, MsgKind::Data(77)) } == 0L, "send enum data var")
  check(match recv_kind_ret(ck, 1L) { Ok(Some(MsgKind::Data(77))) => true; _ => false }, "recv enum data var")
  check(match recv_kind_ret(ck, 1L) { Ok(None) => true; _ => false }, "recv enum none")
  let cc : Channel[Color] = Channel::new(4)
  check(unsafe { cc.send_via(c_fn_ptr(vialib::ext_send), 0L, Color::Green) } == 0L, "send unit enum")
  check(match recv_color_ret(cc, 0L) { Ok(Some(Color::Green)) => true; _ => false }, "recv unit enum")
  check(match recv_color_ret(cc, 0L) { Ok(None) => true; _ => false }, "recv unit enum none")

  // High-concurrency two-thread Channel[String] send_via / fused recv_via (both ret & inline)
  let cmt : Channel[String] = Channel::new(4)
  let mt_done : Channel[Int] = Channel::new(4)
  scope(w, fn(s : Scope) {
    spawn(s, fn() {
      let mut got_n = 0
      let mut len_sum = 0
      while got_n < 1000 && take_str_mt(cmt) is Ok(Some(msg)) {
        len_sum = len_sum + msg.length()
        got_n = got_n + 1
      }
      while got_n < 2000 && (match unsafe { cmt.recv_via(c_fn_ptr(vialib::ext_brecv), 1L) } {
        Ok(m) => Ok(Some(m))
        Err(ms) => Err(ms)
      }) is Ok(Some(msg2)) {
        len_sum = len_sum + msg2.length()
        got_n = got_n + 1
      }
      let _ = mt_done.send(if got_n == 2000 { len_sum } else { -got_n })
    })
    let mut k2 = 0
    let mut exp_sum = 0
    while k2 < 2000 {
      let m = "mt-" + k2.to_string() + "-payload"
      exp_sum = exp_sum + m.length()
      check(unsafe { cmt.send_via(c_fn_ptr(vialib::ext_bsend), 1L, m) } == 0L, "mt send str")
      k2 = k2 + 1
    }
    check(mt_done.recv().unwrap_or(-1) == exp_sum, "mt recv str sum")
  })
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
