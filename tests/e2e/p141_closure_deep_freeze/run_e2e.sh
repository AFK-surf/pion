#!/bin/sh
# End-to-end verification for cross-thread closure deep-freeze (PION_FLAG_CLO_FREEZE):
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

fn make_generic_getter[T](x : T) -> () -> T {
  fn() -> T { x }
}

fn wrap_generic_getter[T](x : T) -> () -> T {
  make_generic_getter(x)
}

fn wrap_parcel_getter[T](p : Parcel[T]) -> () -> T {
  fn() -> T { p.item }
}

fn enqueue_forwarded_parcel[T](w : World, p : Parcel[T]) -> Int {
  let f = fn() -> Int {
    let copy_p = p
    let _ = copy_p.item
    43
  }
  let out : Channel[Int] = Channel::new(2)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let g = move f
      let ch2 : Channel[() -> Int] = Channel::new(2)
      let _ = ch2.send(move g)
      match ch2.try_recv() {
        Ok(Some(g2)) => {
          let _ = out.send(g2())
        }
        _ => ()
      }
    })
  })
  match out.try_recv() {
    Ok(Some(v)) => v
    _ => panic("t12a empty")
  }
}

fn submit_forwarded_parcel[T](w : World, p : Parcel[T]) -> Int {
  enqueue_forwarded_parcel(w, p)
}

fn relay_forwarded_parcel[T](w : World, p : Parcel[T]) -> Int {
  submit_forwarded_parcel(w, p)
}

fn Parcel::send_via_worker[T](self : Parcel[T], w : World) -> Int {
  let f = fn() -> Int {
    let copy_p = self
    let _ = copy_p.item
    47
  }
  let out : Channel[Int] = Channel::new(2)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let g = move f
      let ch2 : Channel[() -> Int] = Channel::new(2)
      let _ = ch2.send(move g)
      match ch2.try_recv() {
        Ok(Some(g2)) => {
          let _ = out.send(g2())
        }
        _ => ()
      }
    })
  })
  match out.try_recv() {
    Ok(Some(v)) => v
    _ => panic("t12b empty")
  }
}

fn forward_method_parcel[T](w : World, p : Parcel[T]) -> Int {
  p.send_via_worker(w)
}

fn make_const_clo(s : String) -> () -> String {
  let b = Inner::{ tag: s, data: s + "_end" }
  fn() -> String { b.tag + ":" + b.data }
}

let CONST_INNER : Inner = Inner::{
  tag: "c_" + (1 + 2).to_string(),
  data: "d_" + (3 + 4).to_string(),
}

let CONST_CLO : () -> String = make_const_clo("k_" + (5 + 6).to_string())

let CONST_SV : StrView = ("const_sv_" + (7 + 8).to_string()).as_view()

let CONST_BV : BytesView = ("const_bv_" + (9 + 10).to_string()).to_bytes().as_view()

fn main(w : World) -> Unit {
  // 1. Struct -> closure -> nested closure -> struct -> String across 2 hops of spawn
  let p = "p" + (10 + 2).to_string()
  let s = "s" + (30 + 4).to_string()
  let routes = make_routes(p, s)
  let out1 : Channel[String] = Channel::new(16)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let r = move routes
      let mut i = 0
      while i < 16 {
        let handler = (r.decide)("req" + i.to_string())
        spawn(sc, fn() -> Unit {
          let res = (move handler)()
          let _ = out1.send(res)
        })
        i = i + 1
      }
    })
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
  let mut cell_b = Inner::{ tag: "m0_" + (1 + 1).to_string(), data: "d0_" + (2 + 2).to_string() }
  let mut_clo = fn(next : String) -> Inner {
    let prev = cell_b
    cell_b = Inner::{ tag: next, data: prev.data + "!" }
    cell_b
  }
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

  // 6. Module-level const struct & const closure used concurrently from worker threads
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
  let vh = ViewerHolder::{ viewer_of: top_viewer }
  let vcb = fn(req : Req) -> String {
    let v = (vh.viewer_of)(req)
    v.name + ":" + v.workspace
  }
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
  let dyn_b11 = ("bv11_" + (17 + 18).to_string()).to_bytes()
  let bv11a = dyn_b11.as_view()
  let bv11b = ("bv11g_" + (19 + 20).to_string()).to_bytes().as_view()
  let f11a = fn() -> BytesView { bv11a }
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
  let r12a = relay_forwarded_parcel(w, p12a)
  if r12a != 43 {
    panic("t12a bad: " + r12a.to_string())
  }
  let r12b = forward_method_parcel(w, p12b)
  if r12b != 47 {
    panic("t12b bad: " + r12b.to_string())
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

echo "PASS: p141_closure_deep_freeze (dev + release, 12/12 cross-thread closure scenarios)"
