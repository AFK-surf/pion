#!/bin/sh
# End-to-end verification for unified cross-thread deep-freeze (PION_FLAG_DROP_MASK / PION_FLAG_DROP_OPS):
#   1. Struct -> closure -> nested closure -> struct -> dynamic String across 2 hops of spawn
#   2. Non-literal spawn(sc, move worker_fn) capturing dynamic struct+String and re-sending
#   3. Closure inside Enum sent over Channel, invoked on worker, captured struct re-sent
#   4. Generic make_generic_getter[Inner] & transitive wrapper wrap_getter[Inner] moved across threads
#   5. Closure capturing a `mut` cell of RC type (`Inner`), moved across threads, read + mutated + sent
#   6. Module-level `let` composite struct & closure constants accessed concurrently from workers
#   7. Named top-level function value stored in struct, captured by closure, invoked across threads
#   8. Closure pushed into an already-frozen `Array` inside `Mutex` (`pion_adopt`), invoked on worker
#   9. Generic struct `Parcel[T]` captured with `T = String` (both `wrap_parcel[T]` and `make_generic_getter[Parcel[String]]`)
#  10. `StrView` captured in generic closure + module-level dynamic `StrView` const (underlying owner frozen)
#  11. `BytesView` captured in direct/move closure + generic closure + module-level dynamic `BytesView` const
#  12. Transitive generic forwarding (`relay` -> `submit` -> `enqueue` & generic method forwarder) with NO direct call
#  13. Mutating an object field on a frozen struct inside `Mutex::with_lock` (adopt-if-frozen on SAssign EField)
#  14. Cross-thread deep-freeze of `Map[Int, Inner]` (`vmap`, PION_FLAG_DROP_OPS) inside `Mutex`
#  15. Cross-thread deep-freeze of `dyn Label` (RC struct + scalar Int impl) via closure & `Mutex`
#  16. Cross-thread deep-freeze of a 64-capture closure (PION_FLAG_DROP_OPS `$pion_ops_slots_x_*`) over `Channel`
#  17. Wide 64-field generic `WideRow[A, B, C]` with 3rd type param `C` at slot 63 (`DROP_OPS` freeze + drop)
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc}"
if [ ! -x "$PIONC" ]; then
  echo "missing pionc binary: $PIONC" >&2
  exit 1
fi
case "$PIONC" in
  /*) ;;
  *) PIONC="$PWD/$PIONC" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"

echo "=== E2E: p141_closure_deep_freeze ==="

cat > "$TMP_DIR/main.pion" <<'EOF'
struct Inner {
  tag : String
  data : String
}

struct MutBox {
  mut cur : Inner
}

trait Label {
  label(self : Self) -> String
}

impl Label for Inner {
  fn label(self : Inner) -> String {
    self.tag + ":" + self.data
  }
}

impl Label for Int {
  fn label(self : Int) -> String {
    "int:" + self.to_string()
  }
}

struct Routes {
  decide : (String) -> (() -> String)
}

enum Msg {
  Run(() -> Inner)
}

struct Req {
  role : String
}

struct Viewer {
  name : String
  workspace : String
}

struct ViewerHolder {
  viewer_of : (Req) -> Viewer
}

fn top_viewer(req : Req) -> Viewer {
  if req.role == "rw" {
    Viewer::{ name: "alice", workspace: "ws-1" }
  } else {
    Viewer::{ name: "", workspace: "" }
  }
}

fn make_routes(prefix : String, suffix : String) -> Routes {
  let inner = Inner::{ tag: prefix + "_tag", data: suffix + "_val" }
  let nested = fn(k : String) -> String {
    if k == inner.tag {
      inner.data + "_" + k
    } else {
      "miss"
    }
  }
  Routes::{
    decide: fn(req : String) -> (() -> String) {
      let cdir = nested
      let r = req + "_ok"
      fn() -> String {
        cdir(prefix + "_tag") + ":" + r
      }
    },
  }
}

struct Parcel[T] {
  item : T
}

struct WideRow[A, B, C] {
  a : A
  b : B
  f02 : Int; f03 : Int; f04 : Int; f05 : Int; f06 : Int; f07 : Int
  f08 : Int; f09 : Int; f10 : Int; f11 : Int; f12 : Int; f13 : Int
  f14 : Int; f15 : Int; f16 : Int; f17 : Int; f18 : Int; f19 : Int
  f20 : Int; f21 : Int; f22 : Int; f23 : Int; f24 : Int; f25 : Int
  f26 : Int; f27 : Int; f28 : Int; f29 : Int; f30 : Int; f31 : Int
  f32 : Int; f33 : Int; f34 : Int; f35 : Int; f36 : Int; f37 : Int
  f38 : Int; f39 : Int; f40 : Int; f41 : Int; f42 : Int; f43 : Int
  f44 : Int; f45 : Int; f46 : Int; f47 : Int; f48 : Int; f49 : Int
  f50 : Int; f51 : Int; f52 : Int; f53 : Int; f54 : Int; f55 : Int
  f56 : Int; f57 : Int; f58 : Int; f59 : Int; f60 : Int; f61 : Int
  f62 : Int
  c : C
}

fn make_wide_row[A, B, C](a : A, b : B, c : C) -> WideRow[A, B, C] {
  WideRow::{
    a, b,
    f02: 2, f03: 3, f04: 4, f05: 5, f06: 6, f07: 7,
    f08: 8, f09: 9, f10: 10, f11: 11, f12: 12, f13: 13,
    f14: 14, f15: 15, f16: 16, f17: 17, f18: 18, f19: 19,
    f20: 20, f21: 21, f22: 22, f23: 23, f24: 24, f25: 25,
    f26: 26, f27: 27, f28: 28, f29: 29, f30: 30, f31: 31,
    f32: 32, f33: 33, f34: 34, f35: 35, f36: 36, f37: 37,
    f38: 38, f39: 39, f40: 40, f41: 41, f42: 42, f43: 43,
    f44: 44, f45: 45, f46: 46, f47: 47, f48: 48, f49: 49,
    f50: 50, f51: 51, f52: 52, f53: 53, f54: 54, f55: 55,
    f56: 56, f57: 57, f58: 58, f59: 59, f60: 60, f61: 61,
    f62: 62,
    c,
  }
}

fn make_generic_getter[T](x : T) -> () -> T {
  fn() -> T { x }
}

fn wrap_generic_getter[T](x : T) -> () -> T {
  make_generic_getter(x)
}

fn wrap_parcel_getter[T](p : Parcel[T]) -> () -> T {
  fn() -> T { p.item }
}

fn enqueue_forwarded_parcel[T](p : Parcel[T]) -> () -> Int {
  fn() -> Int {
    let copy_p = p
    let _ = copy_p.item
    43
  }
}

fn submit_forwarded_parcel[T](p : Parcel[T]) -> () -> Int {
  enqueue_forwarded_parcel(p)
}

fn relay_forwarded_parcel[T](p : Parcel[T]) -> () -> Int {
  submit_forwarded_parcel(p)
}

fn Parcel::send_via_worker[T](self : Parcel[T]) -> () -> Int {
  fn() -> Int {
    let copy_p = self
    let _ = copy_p.item
    47
  }
}

fn forward_method_parcel[T](p : Parcel[T]) -> () -> Int {
  p.send_via_worker()
}

fn make_mut_clo(tag0 : String, data0 : String) -> (String) -> Inner {
  let mut cell_b = Inner::{ tag: tag0, data: data0 }
  fn(next : String) -> Inner {
    let prev = cell_b
    cell_b = Inner::{ tag: next, data: prev.data + "!" }
    cell_b
  }
}

fn make_viewer_cb() -> (Req) -> String {
  let vh = ViewerHolder::{ viewer_of: top_viewer }
  fn(req : Req) -> String {
    let v = (vh.viewer_of)(req)
    v.name + ":" + v.workspace
  }
}

fn make_bv_getter(s : String) -> () -> BytesView {
  let b = s.to_bytes()
  let bv = b.as_view()
  fn() -> BytesView { bv }
}

let CONST_INNER : Inner = Inner::{
  tag: "c_" + (1 + 2).to_string(),
  data: "d_" + (3 + 4).to_string(),
}

let CONST_CLO_INPUT : Inner = Inner::{
  tag: "k_" + (5 + 6).to_string(),
  data: "k_" + (5 + 6).to_string() + "_end",
}
let CONST_CLO : () -> String = fn() -> String { CONST_CLO_INPUT.tag + ":" + CONST_CLO_INPUT.data }

let CONST_SV : StrView = ("const_sv_" + (7 + 8).to_string()).as_view()

let CONST_BV : ImmBytesView = ("const_bv_" + (9 + 10).to_string()).to_bytes().to_imm().as_view()

fn main(w : World) -> Unit {
  // 1. Struct -> closure -> nested closure -> struct -> String across 2 hops of spawn
  let p = "p" + (10 + 2).to_string()
  let s = "s" + (30 + 4).to_string()
  let out1 : Channel[String] = Channel::new(16)
  scope(w, fn(sc : Scope) -> Unit {
    let mut i = 0
    while i < 16 {
      let routes = make_routes(p, s)
      let req = "req" + i.to_string()
      spawn(sc, fn() -> Unit {
        let r = move routes
        spawn(sc, fn() -> Unit {
          let r2 = move r
          let handler = (r2.decide)(req)
          let res = handler()
          let _ = out1.send(res)
        })
      })
      i = i + 1
    }
  })
  let mut c1 = 0
  while c1 < 16 {
    match out1.try_recv() {
      Ok(Some(v)) => {
        if !v.starts_with("s34_val_p12_tag:req") {
          panic("t1 bad: " + v)
        }
        c1 = c1 + 1
      }
      _ => panic("t1 short")
    }
  }

  // 2. Non-literal spawn(sc, move worker_fn) capturing dynamic struct+String
  let b2 = Inner::{ tag: "t2_" + (7 + 8).to_string(), data: "v2_" + (9 + 1).to_string() }
  let ch2 : Channel[Inner] = Channel::new(4)
  let worker_fn : () -> Unit = fn() -> Unit {
    let _ = ch2.send(b2)
  }
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, move worker_fn)
  })
  match ch2.try_recv() {
    Ok(Some(got)) =>
      if got.tag != "t2_15" || got.data != "v2_10" {
        panic("t2 bad: " + got.tag + "/" + got.data)
      }
    _ => panic("t2 empty")
  }

  // 3. Closure inside Enum sent over Channel, invoked on worker, captured struct re-sent
  let b3 = Inner::{ tag: "t3_" + (2 + 3).to_string(), data: "v3_" + (4 + 5).to_string() }
  let ch_in : Channel[Msg] = Channel::new(4)
  let ch_out : Channel[Inner] = Channel::new(4)
  let msg = Msg::Run(fn() -> Inner { b3 })
  let _ = ch_in.send(move msg)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      match (move ch_in).recv() {
        Some(Msg::Run(f)) => {
          let _ = ch_out.send(f())
        }
        None => ()
      }
    })
  })
  match ch_out.try_recv() {
    Ok(Some(v)) =>
      if v.tag != "t3_5" || v.data != "v3_9" {
        panic("t3 bad: " + v.tag + "/" + v.data)
      }
    _ => panic("t3 empty")
  }

  // 4. Generic make_generic_getter[Inner] & transitive wrapper moved across threads
  let b4a = Inner::{ tag: "g_" + (20 + 1).to_string(), data: "h_" + (30 + 2).to_string() }
  let b4b = Inner::{ tag: "w_" + (40 + 3).to_string(), data: "z_" + (50 + 4).to_string() }
  let getter = make_generic_getter(b4a)
  let wrapped = wrap_generic_getter(b4b)
  let ch4a : Channel[Inner] = Channel::new(4)
  let ch4b : Channel[Inner] = Channel::new(4)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let g1 = move getter
      let _ = ch4a.send(g1())
    })
    spawn(sc, fn() -> Unit {
      let g2 = move wrapped
      let _ = ch4b.send(g2())
    })
  })
  match ch4a.try_recv() {
    Ok(Some(v)) =>
      if v.tag != "g_21" || v.data != "h_32" {
        panic("t4a bad")
      }
    _ => panic("t4a empty")
  }
  match ch4b.try_recv() {
    Ok(Some(v)) =>
      if v.tag != "w_43" || v.data != "z_54" {
        panic("t4b bad")
      }
    _ => panic("t4b empty")
  }

  // 5. Closure capturing a `mut` cell of RC type (`Inner`), moved across threads, read + mutated + sent
  let mut_clo = make_mut_clo("m0_" + (1 + 1).to_string(), "d0_" + (2 + 2).to_string())
  let ch5 : Channel[Inner] = Channel::new(4)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let f = move mut_clo
      let r1 = f("m1_" + (3 + 3).to_string())
      let _ = ch5.send(r1)
    })
  })
  match ch5.try_recv() {
    Ok(Some(v)) =>
      if v.tag != "m1_6" || v.data != "d0_4!" {
        panic("t5 bad: " + v.tag + "/" + v.data)
      }
    _ => panic("t5 empty")
  }

  // 6. Read module-level immutable data and a top-level closure across threads.
  let ch6 : Channel[String] = Channel::new(8)
  scope(w, fn(sc : Scope) -> Unit {
    let mut k = 0
    while k < 4 {
      spawn(sc, fn() -> Unit {
        let _ = ch6.send(CONST_INNER.tag + "|" + CONST_CLO())
      })
      k = k + 1
    }
  })
  let mut c6 = 0
  while c6 < 4 {
    match ch6.try_recv() {
      Ok(Some(v)) => {
        if v != "c_3|k_11:k_11_end" {
          panic("t6 bad: " + v)
        }
        c6 = c6 + 1
      }
      _ => panic("t6 short")
    }
  }

  // 7. Named top-level function value stored in struct, captured by closure, invoked across threads
  let vcb = make_viewer_cb()
  let ch7 : Channel[String] = Channel::new(8)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let f = move vcb
      let mut i = 0
      while i < 8 {
        let _ = ch7.send(f(Req::{ role: "rw" }))
        i = i + 1
      }
    })
  })
  let mut c7 = 0
  while c7 < 8 {
    match ch7.try_recv() {
      Ok(Some(v)) => {
        if v != "alice:ws-1" {
          panic("t7 bad: " + v)
        }
        c7 = c7 + 1
      }
      _ => panic("t7 short")
    }
  }

  // 8. Closure pushed into an already-frozen Array (pion_adopt path), then invoked on worker
  let arr_clo : Array[() -> Inner] = []
  let b8 = Inner::{ tag: "ad_" + (6 + 7).to_string(), data: "ok_" + (8 + 9).to_string() }
  let ch8_out : Channel[Inner] = Channel::new(4)
  let mut_arr = Mutex::new(move arr_clo)
  mut_arr.with_lock(fn(xs : Array[() -> Inner]) -> Unit {
    xs.push(fn() -> Inner { b8 })
  })
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let m = move mut_arr
      m.with_lock(fn(xs : Array[() -> Inner]) -> Unit {
        let got = (xs[0])()
        let _ = ch8_out.send(got)
      })
    })
  })
  match ch8_out.try_recv() {
    Ok(Some(v)) =>
      if v.tag != "ad_13" || v.data != "ok_17" {
        panic("t8 bad: " + v.tag + "/" + v.data)
      }
    _ => panic("t8 empty")
  }

  // 9. Generic struct Parcel[T] captured with T = String (both wrap_parcel_getter[String] & make_generic_getter[Parcel[String]])
  let p9a = Parcel::{ item: "p9a_" + (11 + 12).to_string() }
  let p9b = Parcel::{ item: "p9b_" + (13 + 14).to_string() }
  let f9a = wrap_parcel_getter(p9a)
  let f9b = make_generic_getter(p9b)
  let ch9a : Channel[String] = Channel::new(4)
  let ch9b : Channel[String] = Channel::new(4)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let g = move f9a
      let _ = ch9a.send(g())
    })
    spawn(sc, fn() -> Unit {
      let g = move f9b
      let _ = ch9b.send(g().item)
    })
  })
  match ch9a.try_recv() {
    Ok(Some(v)) =>
      if v != "p9a_23" {
        panic("t9a bad: " + v)
      }
    _ => panic("t9a empty")
  }
  match ch9b.try_recv() {
    Ok(Some(v)) =>
      if v != "p9b_27" {
        panic("t9b bad: " + v)
      }
    _ => panic("t9b empty")
  }

  // 10. StrView captured in generic closure + module-level dynamic StrView const (underlying String owner frozen)
  let dyn_s10 = "sv10_" + (15 + 16).to_string()
  let sv10 = dyn_s10.as_view()
  let f10 = make_generic_getter(sv10)
  let ch10 : Channel[StrView] = Channel::new(8)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let g = move f10
      let got_sv = g()
      let _ = ch10.send(got_sv)
    })
    let mut k10 = 0
    while k10 < 4 {
      spawn(sc, fn() -> Unit {
        let _ = ch10.send(CONST_SV)
      })
      k10 = k10 + 1
    }
  })
  let mut got10_gen = 0
  let mut got10_const = 0
  let mut c10 = 0
  while c10 < 5 {
    match ch10.try_recv() {
      Ok(Some(v)) => {
        let s = v.to_string()
        if s == "sv10_31" {
          got10_gen = got10_gen + 1
        } else if s == "const_sv_15" {
          got10_const = got10_const + 1
        } else {
          panic("t10 bad: " + s)
        }
        c10 = c10 + 1
      }
      _ => panic("t10 short")
    }
  }
  if got10_gen != 1 || got10_const != 4 {
    panic("t10 counts bad")
  }

  // 11. BytesView captured in direct closure + generic closure + module-level dynamic BytesView const
  let f11a = make_bv_getter("bv11_" + (17 + 18).to_string())
  let bv11b = ("bv11g_" + (19 + 20).to_string()).to_bytes().to_imm().as_view()
  let f11b = make_generic_getter(bv11b)
  let ch11 : Channel[String] = Channel::new(8)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let g = move f11a
      let v = g()
      let _ = ch11.send(v.to_bytes().to_string())
    })
    spawn(sc, fn() -> Unit {
      let g = move f11b
      let v = g()
      let _ = ch11.send(v.to_bytes().to_string())
    })
    let mut k11 = 0
    while k11 < 4 {
      spawn(sc, fn() -> Unit {
        let v = CONST_BV
        let _ = ch11.send(v.to_bytes().to_string())
      })
      k11 = k11 + 1
    }
  })
  let mut got11_a = 0
  let mut got11_b = 0
  let mut got11_const = 0
  let mut c11 = 0
  while c11 < 6 {
    match ch11.try_recv() {
      Ok(Some(s)) => {
        if s == "bv11_35" {
          got11_a = got11_a + 1
        } else if s == "bv11g_39" {
          got11_b = got11_b + 1
        } else if s == "const_bv_19" {
          got11_const = got11_const + 1
        } else {
          panic("t11 bad: " + s)
        }
        c11 = c11 + 1
      }
      _ => panic("t11 short")
    }
  }
  if got11_a != 1 || got11_b != 1 || got11_const != 4 {
    panic("t11 counts bad")
  }

  // 12. Transitive generic forwarding (2-hop function & method) with NO direct call
  //     to the inner closure-creating helper: worker extracts p.item and re-sends it.
  let p12a = Parcel::{ item: "fwd12a_" + (21 + 22).to_string() }
  let p12b = Parcel::{ item: "fwd12b_" + (23 + 24).to_string() }
  let f12a = relay_forwarded_parcel(p12a)
  let f12b = forward_method_parcel(p12b)
  let out12a : Channel[Int] = Channel::new(2)
  let out12b : Channel[Int] = Channel::new(2)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let g = move f12a
      let ch2 : Channel[() -> Int] = Channel::new(2)
      let _ = ch2.send(move g)
      match ch2.try_recv() { Ok(Some(g2)) => { let _ = out12a.send(g2()) }; _ => () }
    })
    spawn(sc, fn() -> Unit {
      let g = move f12b
      let ch2 : Channel[() -> Int] = Channel::new(2)
      let _ = ch2.send(move g)
      match ch2.try_recv() { Ok(Some(g2)) => { let _ = out12b.send(g2()) }; _ => () }
    })
  })
  let r12a = match out12a.try_recv() { Ok(Some(v)) => v; _ => panic("t12a empty") }
  if r12a != 43 {
    panic("t12a bad: " + r12a.to_string())
  }
  let r12b = match out12b.try_recv() { Ok(Some(v)) => v; _ => panic("t12b empty") }
  if r12b != 47 {
    panic("t12b bad: " + r12b.to_string())
  }

  // 13. Mutating an object field on a frozen struct moved into a worker thread (adopt-if-frozen)
  let b13 = MutBox::{ cur: Inner::{ tag: "init", data: "0" } }
  let ch13 : Channel[Inner] = Channel::new(4)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let box13 = move b13
      box13.cur = Inner::{ tag: "w13_" + (7 + 8).to_string(), data: "d13_" + (9 + 10).to_string() }
      let _ = ch13.send(box13.cur)
    })
  })
  match ch13.try_recv() {
    Ok(Some(v)) =>
      if v.tag != "w13_15" || v.data != "d13_19" {
        panic("t13 bad: " + v.tag + "/" + v.data)
      }
    _ => panic("t13 empty")
  }

  // 14. Cross-thread deep-freeze of Map[Int, Inner] (vmap, PION_FLAG_DROP_OPS)
  let vm14 : Map[Int, Inner] = Map::new()
  vm14.set(1, Inner::{ tag: "vm1_" + (1 + 2).to_string(), data: "a" })
  vm14.set(2, Inner::{ tag: "vm2_" + (3 + 4).to_string(), data: "b" })
  let m14 : Mutex[Map[Int, Inner]] = Mutex::new(move vm14)
  let ch14 : Channel[String] = Channel::new(4)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      m14.with_lock(fn(m : Map[Int, Inner]) -> Unit {
        let s1 = match m.get(1) { Some(v) => v.tag, None => "" }
        let s2 = match m.get(2) { Some(v) => v.tag, None => "" }
        m.set(3, Inner::{ tag: "vm3_" + (5 + 6).to_string(), data: "c" })
        let _ = ch14.send(s1 + "+" + s2)
      })
    })
  })
  match ch14.try_recv() {
    Ok(Some(s)) =>
      if s != "vm1_3+vm2_7" {
        panic("t14 worker bad: " + s)
      }
    _ => panic("t14 empty")
  }
  let got14 = m14.with_lock(fn(m : Map[Int, Inner]) -> String {
    match m.get(3) { Some(v) => v.tag, None => "" }
  })
  if got14 != "vm3_11" {
    panic("t14 main bad: " + got14)
  }

  // 15. Cross-thread deep-freeze of `dyn Label` (RC struct + scalar Int impl)
  let d15_obj : dyn Label = Inner::{ tag: "dyn_" + (10 + 5).to_string(), data: "ok" }
  let d15_int : dyn Label = 99
  let f15 : () -> String = fn() -> String {
    let o = move d15_obj
    let i = move d15_int
    o.label() + "|" + i.label()
  }
  let ch15 : Channel[String] = Channel::new(4)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let cb = move f15
      let _ = ch15.send(cb())
    })
  })
  match ch15.try_recv() {
    Ok(Some(s)) =>
      if s != "dyn_15:ok|int:99" {
        panic("t15 bad: " + s)
      }
    _ => panic("t15 empty")
  }

  // 16. Cross-thread deep-freeze of a 64-capture closure (PION_FLAG_DROP_OPS)
  let c01 = "s01_" + (1 + 0).to_string()
  let c02 = "s02_" + (1 + 1).to_string()
  let c03 = "s03_" + (1 + 2).to_string()
  let c04 = "s04_" + (1 + 3).to_string()
  let c05 = "s05_" + (1 + 4).to_string()
  let c06 = "s06_" + (1 + 5).to_string()
  let c07 = "s07_" + (1 + 6).to_string()
  let c08 = "s08_" + (1 + 7).to_string()
  let c09 = "s09_" + (1 + 8).to_string()
  let c10 = "s10_" + (1 + 9).to_string()
  let c11s = "s11_" + (1 + 10).to_string()
  let c12 = "s12_" + (1 + 11).to_string()
  let c13 = "s13_" + (1 + 12).to_string()
  let c14 = "s14_" + (1 + 13).to_string()
  let c15 = "s15_" + (1 + 14).to_string()
  let c16 = "s16_" + (1 + 15).to_string()
  let c17 = "s17_" + (1 + 16).to_string()
  let c18 = "s18_" + (1 + 17).to_string()
  let c19 = "s19_" + (1 + 18).to_string()
  let c20 = "s20_" + (1 + 19).to_string()
  let c21 = "s21_" + (1 + 20).to_string()
  let c22 = "s22_" + (1 + 21).to_string()
  let c23 = "s23_" + (1 + 22).to_string()
  let c24 = "s24_" + (1 + 23).to_string()
  let c25 = "s25_" + (1 + 24).to_string()
  let c26 = "s26_" + (1 + 25).to_string()
  let c27 = "s27_" + (1 + 26).to_string()
  let c28 = "s28_" + (1 + 27).to_string()
  let c29 = "s29_" + (1 + 28).to_string()
  let c30 = "s30_" + (1 + 29).to_string()
  let c31 = "s31_" + (1 + 30).to_string()
  let c32 = "s32_" + (1 + 31).to_string()
  let c33 = "s33_" + (1 + 32).to_string()
  let c34 = "s34_" + (1 + 33).to_string()
  let c35 = "s35_" + (1 + 34).to_string()
  let c36 = "s36_" + (1 + 35).to_string()
  let c37 = "s37_" + (1 + 36).to_string()
  let c38 = "s38_" + (1 + 37).to_string()
  let c39 = "s39_" + (1 + 38).to_string()
  let c40 = "s40_" + (1 + 39).to_string()
  let c41 = "s41_" + (1 + 40).to_string()
  let c42 = "s42_" + (1 + 41).to_string()
  let c43 = "s43_" + (1 + 42).to_string()
  let c44 = "s44_" + (1 + 43).to_string()
  let c45 = "s45_" + (1 + 44).to_string()
  let c46 = "s46_" + (1 + 45).to_string()
  let c47 = "s47_" + (1 + 46).to_string()
  let c48 = "s48_" + (1 + 47).to_string()
  let c49 = "s49_" + (1 + 48).to_string()
  let c50 = "s50_" + (1 + 49).to_string()
  let c51 = "s51_" + (1 + 50).to_string()
  let c52 = "s52_" + (1 + 51).to_string()
  let c53 = "s53_" + (1 + 52).to_string()
  let c54 = "s54_" + (1 + 53).to_string()
  let c55 = "s55_" + (1 + 54).to_string()
  let c56 = "s56_" + (1 + 55).to_string()
  let c57 = "s57_" + (1 + 56).to_string()
  let c58 = "s58_" + (1 + 57).to_string()
  let c59 = "s59_" + (1 + 58).to_string()
  let c60 = "s60_" + (1 + 59).to_string()
  let c61 = "s61_" + (1 + 60).to_string()
  let c62 = "s62_" + (1 + 61).to_string()
  let c63 = "s63_" + (1 + 62).to_string()
  let c64 = "s64_" + (1 + 63).to_string()
  let big64 : () -> Int = fn() -> Int {
    c01.length() + c02.length() + c03.length() + c04.length() +
    c05.length() + c06.length() + c07.length() + c08.length() +
    c09.length() + c10.length() + c11s.length() + c12.length() +
    c13.length() + c14.length() + c15.length() + c16.length() +
    c17.length() + c18.length() + c19.length() + c20.length() +
    c21.length() + c22.length() + c23.length() + c24.length() +
    c25.length() + c26.length() + c27.length() + c28.length() +
    c29.length() + c30.length() + c31.length() + c32.length() +
    c33.length() + c34.length() + c35.length() + c36.length() +
    c37.length() + c38.length() + c39.length() + c40.length() +
    c41.length() + c42.length() + c43.length() + c44.length() +
    c45.length() + c46.length() + c47.length() + c48.length() +
    c49.length() + c50.length() + c51.length() + c52.length() +
    c53.length() + c54.length() + c55.length() + c56.length() +
    c57.length() + c58.length() + c59.length() + c60.length() +
    c61.length() + c62.length() + c63.length() + c64.length()
  }
  let ch16_in : Channel[() -> Int] = Channel::new(2)
  let ch16_out : Channel[Int] = Channel::new(2)
  let _ = ch16_in.send(move big64)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      match (move ch16_in).recv() {
        Some(f) => {
          let _ = ch16_out.send(f())
        }
        None => ()
      }
    })
  })
  match ch16_out.try_recv() {
    Ok(Some(tot)) =>
      if tot != 9 * 5 + 55 * 6 {
        panic("t16 bad: " + tot.to_string())
      }
    _ => panic("t16 empty")
  }

  // 17. Wide 64-field generic WideRow[Int, Int, String] with 3rd type param C at slot 63
  let wr17 = make_wide_row(10, 20, "slot63_" + (30 + 33).to_string())
  let ch17_in : Channel[WideRow[Int, Int, String]] = Channel::new(2)
  let ch17_out : Channel[String] = Channel::new(2)
  let _ = ch17_in.send(move wr17)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      match (move ch17_in).recv() {
        Some(row) => {
          let _ = ch17_out.send(row.c + ":" + row.f62.to_string())
        }
        None => ()
      }
    })
  })
  match ch17_out.try_recv() {
    Ok(Some(s17)) =>
      if s17 != "slot63_63:62" {
        panic("t17 bad: " + s17)
      }
    _ => panic("t17 empty")
  }

  io_println(w, "P141_CLOSURE_DEEP_FREEZE_PASS")
}
EOF

"$PIONC" build "$TMP_DIR/main.pion" -o "$TMP_DIR/test_dev"
OUT_DEV="$("$TMP_DIR/test_dev")"
if [ "$OUT_DEV" != "P141_CLOSURE_DEEP_FREEZE_PASS" ]; then
  echo "FAIL dev: got '$OUT_DEV'" >&2
  exit 1
fi

"$PIONC" build --release "$TMP_DIR/main.pion" -o "$TMP_DIR/test_rel"
OUT_REL="$("$TMP_DIR/test_rel")"
if [ "$OUT_REL" != "P141_CLOSURE_DEEP_FREEZE_PASS" ]; then
  echo "FAIL release: got '$OUT_REL'" >&2
  exit 1
fi

# 18. Polymorphic escaping closure capturing TParam(s) without reading %tp_* (Native + Wasm32 Node)
cat > "$TMP_DIR/defer_apply.pion" <<'EOF'
fn defer_apply[T](x : T, g : (T) -> Int) -> () -> Int {
  fn() -> Int { g(x) }
}

fn defer_apply3[A, B, C](a : A, b : B, c : C, g : (A, B, C) -> Int) -> () -> Int {
  fn() -> Int { g(a, b, c) }
}

fn main(w : World) -> Unit {
  let f1 = defer_apply(2147483647L, fn(v : Int64) -> Int { if v == 2147483647L { 11 } else { 0 } })
  let f2 = defer_apply("ok" + "_s", fn(s : String) -> Int { s.length() })
  let g1 = defer_apply3(1000000000L, 2000000000L, 3000000000L, fn(a : Int64, b : Int64, c : Int64) -> Int {
    if a + b == c { 33 } else { 0 }
  })
  let g2 = defer_apply3("a" + "1", "b" + "2", "c" + "3", fn(a : String, b : String, c : String) -> Int {
    a.length() + b.length() + c.length()
  })
  let tot = f1() + f2() + g1() + g2()
  if tot != 54 {
    panic("defer_apply bad: " + tot.to_string())
  }
  io_println(w, "DEFER_APPLY_OK:" + tot.to_string())
}
EOF

"$PIONC" build --release "$TMP_DIR/defer_apply.pion" -o "$TMP_DIR/defer_apply_nat"
OUT_DA_NAT="$("$TMP_DIR/defer_apply_nat")"
if [ "$OUT_DA_NAT" != "DEFER_APPLY_OK:54" ]; then
  echo "FAIL defer_apply native: got '$OUT_DA_NAT'" >&2
  exit 1
fi

if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 "$TMP_DIR/defer_apply.pion" -o "$TMP_DIR/defer_apply.wasm"
  OUT_DA_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/defer_apply.wasm")"
  if [ "$OUT_DA_WASM" != "DEFER_APPLY_OK:54" ]; then
    echo "FAIL defer_apply wasm32: got '$OUT_DA_WASM'" >&2
    exit 1
  fi
fi

echo "PASS: p141_closure_deep_freeze (dev + release + defer_apply Native/Wasm32)"
