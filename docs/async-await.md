# `async` / `.await`: a tutorial

`.await` lets code that waits for a callback read from top to bottom.
This page shows how to use it, by example.
The rules, with every error and limit, are `SPEC.md` §3.8; where the two seem to differ, `SPEC.md` is right.

The examples below are one program: put them in one file, in this order, and run `pionc test` on it (it has no `main`).

## From a callback to `.await`

A function that answers through a callback marks it `async`:

```pion
struct Timer {
  mut parked : Array[() -> Unit]
}

fn Timer::sleep(self : Timer, _ms : Int, async k : () -> Unit) -> Unit {
  self.parked.push(k)
}

/// Answers everyone who sleeps, until nobody does.
fn Timer::run(self : Timer) -> Unit {
  while self.parked.length() > 0 {
    let k = self.parked.remove(0)
    k()
  }
}
```

`async` is a promise by the author: `k` is called exactly once, now or later.
The compiler reports a body that never mentions `k`, but not a path that forgets it, and whoever waits there waits forever.

An `async fn` waits for such a function with `.await`:

```pion
async fn total(t : Timer, prices : Array[Int]) -> Int {
  let mut sum = 0
  for p in prices {
    t.sleep(1).await
    if p < 0 { return -1 }
    sum += p
  }
  sum
}
```

It is an ordinary function with a callback at the end: `fn total(t : Timer, prices : Array[Int], k : (Int) -> Unit) -> Unit`.
Ordinary code starts it by passing one:

```pion
fn start(world : World, t : Timer) -> Unit {
  total(t, [1, 2, 3], fn(sum) { io_println(world, "sum \{sum}") })   // sum 6
  t.run()
}
```

There is nothing else to set up: no future type, no executor.
`main` starts async code the same way, since it cannot be `async` itself.

The callback stands after the last parameter that has to be given, before those with a default or a label, and takes nothing where there is no result:

```pion
async fn connect(t : Timer, host : String, port : Int = 80) -> Int {
  t.sleep(1).await
  host.length() + port
}

async fn warm_up(t : Timer) -> Unit {
  let _ = connect(t, "a").await + connect(t, "b", 8080).await
}

fn start_more(world : World, t : Timer) -> Unit {
  connect(t, "a", fn(n) { io_println(world, "\{n}") })          // 81
  connect(t, "a", fn(n) { io_println(world, "\{n}") }, 8080)    // 8081
  warm_up(t, fn() { io_println(world, "warm") })                // warm
  t.run()
}
```

Another `async fn` writes `.await` instead of the callback.
Leaving both out is an error (`E_ASYNC`), so a wait cannot be forgotten:

```pion
async fn twice(t : Timer) -> Int {
  total(t, [1, 2]).await + total(t, [3]).await
}
```

## Closures, and functions that are not marked

A closure can be `async` too:

```pion
async fn with_closure(t : Timer) -> Int {
  let double = async fn(n : Int) -> Int {
    t.sleep(1).await
    n * 2
  }
  double(4).await
}
```

Without `-> Int` it gives what a plain closure would: what is wanted where it goes, or else what its body gives.
Where that leaves a part open, as `None`, `[]` and `Ok(1)` do, write `-> R` (`E_MISSING_TYPE`).

A function whose callback is not marked, or a function value from a parameter or a field, is awaited through a closure literal that takes the callback:

```pion
fn old_style(n : Int, k : (Int) -> Unit) -> Unit {
  k(n + 1)
}

async fn adapter() -> Int {
  (fn(k) { old_style(1, k) }).await
}
```

By writing it you promise what `async` on the parameter would have promised: one call.

Where a plain function is wanted and nobody waits, as for an event handler, a plain closure starts an async one in place:

```pion
struct Button {
  click : () -> Unit
}

fn button(world : World, t : Timer) -> Button {
  Button::{
    click: fn() {
      (async fn() -> Unit {
        let sum = total(t, [1, 2]).await
        io_println(world, "clicked \{sum}")
      })(fn() { })
    },
  }
}
```

A `test` does the same, since it cannot wait either.
Check at its end that everything was answered: an `assert` after a wait that never ends does not run, and the test would pass.

```pion
test "total" {
  let t = Timer::{ parked: [] }
  let mut done = false
  (async fn() -> Unit {
    assert(total(t, [1, 2, 3]).await == 6, "sum")
    assert(total(t, [1, -2, 3]).await == -1, "stops at a negative price")
  })(fn() { done = true })
  t.run()
  assert(done, "a wait was never answered")
}
```

## Errors with `#try`

`?` works on `Result` and `Option` as everywhere.
An enum with more ways to end can have it as well, with `#try`:

```pion
#try
enum Exit[X] {
  Succeeded(X)
  Failed(String)
  Interrupted
}

async fn fetch(t : Timer, url : String) -> Exit[Int] {
  t.sleep(1).await
  if url == "" { Exit::Failed("no url") } else { Exit::Succeeded(url.length()) }
}

async fn both(t : Timer, a : String, b : String) -> Exit[Int] {
  let x = fetch(t, a).await?
  let y = fetch(t, b).await?
  Exit::Succeeded(x + y)
}
```

`?` takes the value out of the first variant and returns any other one, `Failed` and `Interrupted` alike, from `both`.
Such a value cannot be dropped by accident (`E_UNHANDLED_RESULT`): use `?`, or a `match` that says what each variant means here.

## Loops

A retry is a loop:

```pion
async fn retry(t : Timer, urls : Array[String]) -> Exit[Int] {
  for url in urls {
    if fetch(t, url).await is Exit::Succeeded(n) { return Exit::Succeeded(n) }
    t.sleep(100).await
  }
  Exit::Failed("no url worked")
}
```

Do not write it as an `async fn` that awaits itself: when every call is answered at once, that uses stack for each try, and a loop does not.
A loop whose waits are all answered at once does not let other tasks run in between, and does not notice a cancellation.

**A callee puts what must come first before its callback.**
What it does after the callback may run later than it looks:

```pion
fn note(log : Array[String], i : Int, async k : () -> Unit) -> Unit {
  k()
  log.push("after " + i.to_string())
}

async fn order(t : Timer, log : Array[String]) -> Unit {
  for i in 0..<3 {
    if i == 1 { t.sleep(1).await }   // only round 1 really waits
    log.push("round " + i.to_string())
    note(log, i).await
  }
  log.push("end")
}
// round 0, after 0, round 1, round 2, after 2, end, after 1
```

Round 0 never really waited, so round 1 began after `note` had finished.
Round 1 did, so its `note` called back into the rest of the loop, and `after 1` came last.

## What to keep out of a wait

While a function waits, other code runs, and the function may go on after its caller has returned:

- Release a lock before the wait: `m.with_lock(fn(v) { ... })`, then `.await`. A bare `m.lock()` held across one is reported.
  An `async` closure started inside such a callback cannot use the value, or a part of it (`E_NOT_SEND`): take a number or a copy as `Send` data out first (`let n = v.length()`).
  A function that is in the guarded value is called under the lock as well, so it does not wait: guard `Send` data that says what to call, and call it after the lock is released.
- Open a `scope` between two waits, never around one: no `Scope` may be in sight of a `.await` (`E_SCOPE_ESCAPE`).
- Hand a value over with `move` before the wait, or make it after (`E_NOT_SEND`). In `f(move x, g().await)` the wait comes first: bind `g().await` before the call.
  What a wait gives cannot be handed over: wait for `Send` data, and make the value from it.
- Read again what others can change through a reference; your own locals keep their values.

An address (`bytes_data_ptr(b)`, `s.as_cstr()`) stays good across a wait: in an `unsafe async fn`, or an async body with something `unsafe` in it, a wait keeps every named value in scope at least to the end of its block, mentioned again or not.
A callback you write by hand keeps only what it mentions.

## `Strong` and `Weak`

A named local that may keep a `Strong` alive lives at least to the end of its block, and may live a little longer, at most to the next real wait after that:

```pion
struct Data {
  n : Int
}

async fn lives(t : Timer, log : Array[Bool]) -> Unit {
  let mut w : Weak[Data] = Weak::empty()
  if true {
    let s = Strong::new(Data::{ n: 1 })
    w = s.downgrade()
    t.sleep(1).await
    log.push(w.is_alive())    // true: the block of `s` has not ended
  }
  // here `w.is_alive()` is true or false: `s` may go now, or a little later
  t.sleep(1).await
  log.push(w.is_alive())      // false
}
```

So do not use the last `Strong` going away as a signal. Call something that ends the work.

A waiting function holds its locals.
If it waits for an object that it holds itself, and is never answered, neither goes away:

```pion
struct Hub {
  mut waiters : Array[() -> Unit]
}

fn Hub::wait(self : Hub, async k : () -> Unit) -> Unit {
  self.waiters.push(k)
}

async fn leaks(h : Strong[Hub]) -> Unit {
  h.get().wait().await    // h -> its waiters -> this function -> h
}
```

Hold a `Weak`, and upgrade it in a function that is not `async`, so that the async body never has a name for the object:

```pion
fn wait_weak(w : Weak[Hub], async k : () -> Unit) -> Unit {
  match w.upgrade() {
    Some(h) => h.wait(k)
    None => k()
  }
}

async fn fine(w : Weak[Hub]) -> Unit {
  wait_weak(w).await      // goes away with the hub
}
```
