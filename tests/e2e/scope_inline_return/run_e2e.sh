#!/bin/sh
# End-to-end verification that `return` inside an inlined `scope(w, fn(s) { ... })`
# exits only the scope closure, runs `pion_scope_end` (joining all spawned workers),
# releases scope-local RC values without double-freeing outer locals, and resumes
# execution after `scope(...)` in dev, release, ASan/LSan, and Wasm32 builds.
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

echo "=== E2E: scope_inline_return ==="

cat > "$TMP_DIR/main.pion" <<'EOF'
fn mark_unit(a : AtomicInt, v : Int) -> Unit {
  let _ = a.fetch_add(v)
}

fn early_return_in_scope(w : World, take_early : Bool) -> String {
  let outer_s = "outer_" + take_early.to_string()
  let mut outer_mut = "init"
  let done = AtomicInt::new(0)
  let ch : Channel[String] = Channel::new(4)
  scope(w, fn(s : Scope) -> Unit {
    let local_s = "worker_" + (40 + 2).to_string()
    spawn(s, fn() -> Unit {
      // Spin briefly so an unjoined scope would race with the caller reading `done`.
      let mut k = 0
      let mut acc = 0
      while k < 200000 {
        acc = acc + (k & 3)
        k = k + 1
      }
      if acc >= 0 {
        let _ = done.fetch_add(7)
        let _ = ch.send(local_s)
      }
    })
    outer_mut = "updated_" + take_early.to_string()
    if take_early {
      return mark_unit(done, 1)
    }
    let _ = done.fetch_add(100)
  })
  let got = match ch.try_recv() {
    Ok(Some(v)) => v
    _ => "MISSING"
  }
  outer_s + ":" + outer_mut + ":" + done.load().to_string() + ":" + got
}

fn nested_scope_returns(w : World) -> Int {
  let acc = AtomicInt::new(0)
  scope(w, fn(s1 : Scope) -> Unit {
    scope(w, fn(s2 : Scope) -> Unit {
      spawn(s2, fn() -> Unit {
        let _ = acc.fetch_add(10)
      })
      return
    })
    spawn(s1, fn() -> Unit {
      let _ = acc.fetch_add(20)
    })
    return
  })
  acc.load() + 5
}

fn helper_with_scope_and_option(w : World, x : Int) -> Option[Int] {
  let acc = AtomicInt::new(x)
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = acc.fetch_add(3)
    })
    if x > 0 {
      return
    }
    let _ = acc.fetch_add(99)
  })
  if acc.load() == 7 {
    return Some(7)
  }
  return None
}

fn tco_with_scope(w : World, n : Int, acc : Int) -> Int {
  if n <= 0 {
    return acc
  }
  let step = AtomicInt::new(0)
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = step.fetch_add(n)
    })
    return
  })
  tco_with_scope(w, n - 1, acc + step.load())
}

fn tco_return_inside_scope(w : World, n : Int, acc : AtomicInt) -> Unit {
  if n <= 0 {
    return
  }
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = acc.fetch_add(1000)
    })
    let _ = acc.fetch_add(1)
    return tco_return_inside_scope(w, n - 1, acc)
  })
}

fn indirect_closure_scope(w : World, early : Bool) -> Int {
  let acc = AtomicInt::new(0)
  let body = fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = acc.fetch_add(11)
    })
    if early {
      return
    }
    let _ = acc.fetch_add(100)
  }
  scope(w, body)
  acc.load()
}

fn main(w : World) -> Unit {
  let r1 = early_return_in_scope(w, true)
  let r2 = early_return_in_scope(w, false)
  let r3 = nested_scope_returns(w)
  let r4 = match helper_with_scope_and_option(w, 4) {
    Some(v) => v
    None => -1
  }
  let r4b = match helper_with_scope_and_option(w, 0) {
    Some(_) => -1
    None => 1
  }
  let r5 = tco_with_scope(w, 5, 0)
  let r6 = indirect_closure_scope(w, true)
  let tco_acc = AtomicInt::new(0)
  tco_return_inside_scope(w, 4, tco_acc)
  let r7 = tco_acc.load()
  io_println(
    w,
    r1 + "|" + r2 + "|" + r3.to_string() + "|" + (r4 + r4b).to_string() + "|" + r5.to_string() + "|" + r6.to_string() + "|" + r7.to_string(),
  )
}
EOF

EXPECTED="outer_true:updated_true:8:worker_42|outer_false:updated_false:107:worker_42|35|8|15|11|4004"

"$PIONC" build "$TMP_DIR/main.pion" -o "$TMP_DIR/test_dev"
OUT_DEV="$("$TMP_DIR/test_dev")"
if [ "$OUT_DEV" != "$EXPECTED" ]; then
  echo "FAIL dev: got '$OUT_DEV' expected '$EXPECTED'" >&2
  exit 1
fi

"$PIONC" build --release "$TMP_DIR/main.pion" -o "$TMP_DIR/test_rel"
OUT_REL="$("$TMP_DIR/test_rel")"
if [ "$OUT_REL" != "$EXPECTED" ]; then
  echo "FAIL release: got '$OUT_REL' expected '$EXPECTED'" >&2
  exit 1
fi

# ASan/LSan and TSan verification (uses prebuilt CI sanitizer runtimes when provided)
CC_BIN="${CC:-cc}"
UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
fi
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
TSAN_RT="${PION_TSAN_RT_LIB:-}"
if { [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; } || { [ -n "$TSAN_RT" ] && [ -f "$TSAN_RT" ]; }; then
  "$PIONC" build --release --emit-obj "$TMP_DIR/main.o" "$TMP_DIR/main.pion"
fi
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  "$CC_BIN" -fsanitize=address "$TMP_DIR/main.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/test_asan"
  OUT_ASAN="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/test_asan")"
  if [ "$OUT_ASAN" != "$EXPECTED" ]; then
    echo "FAIL asan: got '$OUT_ASAN' expected '$EXPECTED'" >&2
    exit 1
  fi
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
fi
if [ -n "$TSAN_RT" ] && [ -f "$TSAN_RT" ]; then
  "$CC_BIN" -fsanitize=thread "$TMP_DIR/main.o" "$TSAN_RT" -lm -lpthread -o "$TMP_DIR/test_tsan"
  OUT_TSAN="$(TSAN_OPTIONS="halt_on_error=1" "$TMP_DIR/test_tsan")"
  if [ "$OUT_TSAN" != "$EXPECTED" ]; then
    echo "FAIL tsan: got '$OUT_TSAN' expected '$EXPECTED'" >&2
    exit 1
  fi
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ] && [ "$UNAME_S" != "Darwin" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but TSan runtime archive is missing" >&2
  exit 1
fi

if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 "$TMP_DIR/main.pion" -o "$TMP_DIR/test.wasm"
  OUT_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/test.wasm")"
  if [ "$OUT_WASM" != "$EXPECTED" ]; then
    echo "FAIL wasm32: got '$OUT_WASM' expected '$EXPECTED'" >&2
    exit 1
  fi
fi

# Flow-sensitive bounds facts established inside `scope` (via `if ... { return }`
# or `guard ... else { return }`, or invalidated via `clear()` before early `return`)
# MUST NOT leak past `@scope_end` and suppress OOB panics.
cat > "$TMP_DIR/oob_probes.pion" <<'EOF'
fn probe_param_arr(w : World, xs : Array[Int]) -> Int {
  scope(w, fn(s : Scope) -> Unit {
    if xs.length() < 3 {
      return
    }
  })
  xs[2] + 1000
}

fn probe_guard_arr(w : World, xs : Array[Int]) -> Int {
  scope(w, fn(s : Scope) -> Unit {
    guard xs.length() >= 3 else { return }
  })
  xs[2] + 1000
}

fn probe_local_arr(w : World) -> Int {
  let xs : Array[Int] = []
  xs.push(7)
  scope(w, fn(s : Scope) -> Unit {
    if xs.length() < 3 {
      return
    }
  })
  xs[2] + 1000
}

fn probe_clear_arr(w : World, c : Bool) -> Int {
  let xs = [1, 2, 3, 4]
  let _ = xs[2]
  scope(w, fn(s : Scope) -> Unit {
    xs.clear()
    if c {
      return
    }
    if xs.length() < 3 {
      return
    }
  })
  xs[2] + 1000
}

fn probe_str(w : World, t : String) -> Int {
  scope(w, fn(s : Scope) -> Unit {
    if t.length() < 4 {
      return
    }
  })
  t.code_unit_at(3) + 1000
}

fn main(w : World) -> Unit {
  let args = world_args(w)
  let which = if args.length() > 1 { args[1] } else { "param" }
  let r = if which == "param" {
    probe_param_arr(w, [7])
  } else if which == "guard" {
    probe_guard_arr(w, [7])
  } else if which == "local" {
    probe_local_arr(w)
  } else if which == "clear" {
    probe_clear_arr(w, true)
  } else {
    probe_str(w, "a")
  }
  io_println(w, r.to_string())
}
EOF

"$PIONC" build "$TMP_DIR/oob_probes.pion" -o "$TMP_DIR/oob_dev"
"$PIONC" build --release "$TMP_DIR/oob_probes.pion" -o "$TMP_DIR/oob_rel"
for bin in "$TMP_DIR/oob_dev" "$TMP_DIR/oob_rel"; do
  for mode in param guard local clear str; do
    if "$bin" "$mode" > "$TMP_DIR/oob.out" 2> "$TMP_DIR/oob.err"; then
      echo "FAIL ($bin $mode): expected OOB panic, got exit 0 stdout='$(cat "$TMP_DIR/oob.out")'" >&2
      exit 1
    fi
    if ! grep -q "out of bounds" "$TMP_DIR/oob.err"; then
      echo "FAIL ($bin $mode): expected 'out of bounds' panic, got stderr='$(cat "$TMP_DIR/oob.err")'" >&2
      exit 1
    fi
  done
done

echo "PASS: scope_inline_return (dev + release + sanitizers + wasm32 + OOB join soundness)"
