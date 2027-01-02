# Pion Diagnostics Reference

Every diagnostic emitted by `pionc check --json` carries a stable `code`, a concise `fixit`, and (when a source patch is known) an `edits` array where each edit carries `"applicability": "machine"` (deterministic, safe to apply blindly) or `"applicability": "maybe"` (contains placeholders, needs follow-up edits, or settles what only the author can). `pionc check --fix` applies the first kind alone.

The before/after pairs below are **executable tests**.
`compiler/src/core/diagnostics_doc_test.pion` verifies that every `pion before` block triggers its section's code and every `pion after` block checks with 0 diagnostics.

---

## Core Diagnostics

### E_TYPE_MISMATCH

A value's type does not match the expected type; fix the expression or update the declared type.

Common causes include a function body returning a different type than its declared return type, assigning to an immutable `let`, or passing the wrong argument type.

`E_TYPE_MISMATCH` is also emitted for non-regular polymorphic recursion whose type arguments grow unboundedly inside a recursive generic call cycle (for example, passing `Array[T]` or `Option[T]` for `T` along a cycle). There is no automatic edit for this case; break the growth cycle by keeping type parameters unchanged or permuted across recursive calls, erasing/boxing the recursive representation with a non-growing type, or converting the recursion to an explicit loop.

`E_TYPE_MISMATCH` is also emitted when the function passed to `scope`, `spawn`, `Mutex::with_lock` or `FixedArray::makei` does not have the parameters or the result the built-in calls it with. There is no automatic edit, because a removed parameter may be used in the body. Write instead:

- `spawn(s, fn(w2 : World) -> Unit { ... })`: remove the parameter and use the `World` from outside (`fn() -> Unit { io_println(w, ...) }`); a task receives nothing from `spawn`.
- `spawn(s, f)` where `f` takes arguments or returns a value: wrap the call, `fn() -> Unit { let _ = f(x) }`, and send a result back through a `Channel` or `Mutex`.
- `scope(w, fn() { ... })`: take the scope, `fn(s : Scope) -> Unit { ... }` (`_s` when unused).
- `m.with_lock(fn() { ... })`: take the guarded value, `fn(v : T) { ... }` (`_v` when unused).
- `FixedArray::makei(n, fn() { ... })`: take the index, `fn(i : Int) -> T { ... }` (`_i` when unused).

`E_TYPE_MISMATCH` is also emitted when a built-in operation gets a value of another type than it takes: an argument, an index, a bound, a map key, or an operand of `<<` and `>>`. Only `panic(e)` and `abort(e)` have a `"machine"` edit, because anywhere else the text or the number of a value may not be what belongs there; a `"maybe"` edit writes what loses nothing (see "What a value lacks"). Write instead:

- `panic(e)` where `e` is no `String`: `panic(e.to_string())`, the field with the text (`panic(e.message)`), or a `match` that says what went wrong. `check --fix` writes the first where `e` has that method, else `panic()`: the call used to stop like that, without a word of `e`.
- `io_println(w, n)`, `fs_write(w, path, n)`: `n.to_string()` for a number; for bytes `fs_write_bytes(w, path, b)`.
- `s.slice(a, b)`, `b[i]` with an `Int64`: `i.to_int()`.
- `m.get(k)`: the key in the type the map holds. A `struct` is not the tuple of its fields: `m.get((k.a, k.b))`.
- `x << n` where `x` is no integer: convert first, `x.to_int() << n`.
- `Some(a, b)`, `Ok(a, b)`: one value, `Some((a, b))`. The second used to be dropped.

`E_TYPE_MISMATCH` is also emitted when `Array::contains`, `Array::index_of`, `FixedArray::contains`, `FixedArray::index_of`, `ImmArray::contains`, or `ImmArray::index_of` is called on a non-`Eq` element type (such as a struct or payload enum without `#derive(Eq)` / `impl Eq`, a function type, or a `Map`). There is no automatic edit because value equality semantics are user-defined; add `#derive(Eq)` or `impl Eq` on your type, or write an explicit loop comparing the desired fields or matching variants.

`E_TYPE_MISMATCH` is also emitted for an orphan user-trait `impl Trait for T` where neither `Trait` nor `T` is declared in the current package (built-in types such as `Int` and `String` may only receive `impl Trait for T` in the package that declares `Trait`). There is no automatic edit because moving an `impl` across packages or wrapping a type changes API ownership. Move the `impl` into the package that declares `Trait` or `T` (only `Trait`'s package for built-in types), or wrap `T` in a local struct and implement `Trait` for that wrapper.

`E_TYPE_MISMATCH` is also emitted when the result of a generic call repeats a type parameter that the call leaves open, and a later use asks for a different type at each place: after `let p = dup([])` with `fn dup[T](x : T) -> (T, T)`, `p` cannot be an `(Array[Int], Array[Bool])`, because both parts are the same array. There is no automatic edit, because sharing one value may have been the intent. Make one value for each type, `([], [])`, or give both places the same type.

`E_TYPE_MISMATCH` is also emitted when the step of a C-style `for` declares a variable, as in `for let mut i = 0; i < n; let s = next() { ... }`. There is no automatic edit, because the step is no block that could read the name, so what it was meant for is not known: after a `continue`, the body used to read it in place of an outer variable of the same name. Write instead:

- A value that the next iteration uses: `let mut s = first()` before the loop, and `s = next()` as the step.
- A value that one iteration uses: `let s = next()` in the body.
- A call whose result is not needed: `let _ = next()` as the step.

`E_TYPE_MISMATCH` is also emitted when alternatives of a `|` or-pattern in a `match` arm (`Pat1 | Pat2 => ...`) do not bind the exact same set of variable names (for example `A(x) | B(y)` or `A(x) | B(_)`) or bind a shared name with incompatible types (for example `A(x) | B(x)` where `A` carries `Int` and `B` carries `String`, or `A(R) | B(S)`). There is no automatic edit because splitting into separate arms duplicates the guard/body and renaming or discarding bindings depends on intent. If a binding is unused, replace it with `_`; otherwise bind the same variable names with the same types in every `|` alternative (reordering inside patterns such as `A((x, y)) | B((y, x))` is allowed when each name keeps its type), or split the arm into separate `match` arms.

```pion before
pub fn add(a : Int, b : Int) -> String {
  a + b
}
```

```pion after
pub fn add(a : Int, b : Int) -> Int {
  a + b
}
```

### What a value lacks (`E_TYPE_MISMATCH`)

Where little makes a value one of the type that is wanted, the fix-it says what, and a `"maybe"` edit writes it at the value, also within a tuple, an array literal, a container that is filled there or a closure:

| Wanted | There is | With the edit |
|---|---|---|
| `Option[Int]`, `Result[Int, E]` | `n`, an `Int` | `Some(n)`, `Ok(n)` |
| `Option[Double]` | `n`, an `Int`, or `0` | `Some(n.to_double())`, `Some(0.0)` |
| `Int` | `Some(n)` | `n` |
| `Result[Int, E]` | `Some(n)` | `Ok(n)` |
| `Int64`, `Double`, `Char`, `Byte` | `3`, `3`, `"a"`, `0x1F` | `3L`, `3.0`, `'a'`, `0x1F.to_byte()` |
| `Array[Int64]` | `Array::make(n, 0)` | `Array::make(n, 0L)` |
| `Int64`, `Double`, `String` | `n`, an `Int` | `n.to_int64()`, `n.to_double()`, `n.to_string()` |
| `Double` | `a / b`, of two `Int`s | `a.to_double() / b.to_double()`: `(a / b).to_double()` has lost the fraction |
| `Double` | `n.sqrt()` with an `Int` | `n.to_double().sqrt()` |
| `Int` | `xs.length` | `xs.length()` |
| `(Bool) -> Unit` | `flag.set`, a method | `fn(v) { flag.set(v) }` |
| `Bool` | `n`, an `Option[Int]`, an `Int`, an `Array[Int]` | `n is Some(_)`, `n != 0`, `n.length() > 0` |
| `Result[Unit, E]` | a block that ends in a statement | the block with `Ok(())` at its end |
| `Array[Int]` | a block that ends in `out.push(n)` | the block with `out` at its end |
| `Exit[Int]`, a `#try` enum | `n`, an `Int` | `Exit::Done(n)`, its first variant |

What may lose something is only said: `n.to_int()` for an `Int64`, `x.to_int()` for a `Double`. A number that is too big for the wanted type, as `5_000_000_000L` for a `UInt`, stays as it is. A function that ends in `Some(n)` but returns an `Int` gets the edit at its result type, `-> Option[Int]`, and so does one that ends in `Some(n)` instead of `Ok(n)`.

Often the value is an `Option` or a `Result` that holds what is wanted. In a function that returns one as well the edit is a `?` behind it. Elsewhere there is no edit, as nothing shows what is to be done without a value:

```pion
fn count(m : Map[String, Int], w : String) -> Unit {
  m.set(w, m.get(w) + 1)            // `m.get(w).unwrap_or(0) + 1`
}

fn port(args : Map[String, String]) -> Int {
  guard args.get("port") is Some(s) else { return 80 }
  s.to_int()                        // `s.to_int().unwrap_or(80)`
}
```

A `Result[Bool, E]` as a condition gets a `?` where the function can hand on the error, since `r is Ok(true)` would drop it:

```pion
fn wide(s : String) -> Result[Bool, String] { if s == "" { Err("empty") } else { Ok(s.length() > 80) } }

fn cut(s : String) -> Result[String, String] {
  if wide(s) { Ok(s.slice(0, 80)) } else { Ok(s) }   // write `?` behind the `Result[Bool, String]` (4:13)
}
```

If the branches of an `if`, the arms of a `match` or the elements of an array literal differ, one that is written as `None` or `Some(...)` is right, and the others lack it. If none is, the `Option` is wrong, as `s.to_int()` in `if s == "" { 0 } else { s.to_int() }`. Of numbers those are changed that lose nothing: with an `Int64`, `if n == 0L { 0 } else { n * 1000 }` is to be `if n == 0L { 0L } else { n * 1000L }`. If a variable begins as a number and its uses want another type, that number is written as one. The same report has the edits for the numbers that the variable is reckoned with:

```pion
fn mean(xs : Array[Double]) -> Double {
  let mut s = 0                     // `0.0`
  let mut n = 0
  for x in xs { s = s + x; n = n + 1 }   // give `s` (2:3) a value of type `Double`
  s / n                             // `n.to_double()`
}
```

### One mistake in several places (`E_TYPE_MISMATCH`)

What one change mends is one report, at the first place. Its fix-it names the others, as in `(also at 7:12, b.pion:3:5)`, and its `edits` are for all of them.
Nothing is reported of what a mistake leaves unknown, so there may be more to report when it is mended: check again.

```pion
struct Team { lead : Person }             // unknown type `Person`; ... (also at 3:13)

fn name(p : Person) -> String { p.nam }   // nothing about `p.nam` yet
```

Values of a wrong type that all have it from one declaration are one report too. It says what to do at the first of them, and which declaration to change, to what type, if that is wrong instead:

```pion
struct Person { name : Int }

fn hi(p : Person) -> String { "hi " + p.name }   // use matching operand types for `+`, or declare `Person.name` (1:24) as `String` (also at 5:35)

fn len(p : Person) -> Int { p.name.length() }
```

So it is with a parameter, the result of a function, a constant, what a variant holds and a `let` with a type. The `"maybe"` edit is for the declaration.

A type is only proposed if it would do: `pionc` checks the package again as if it were declared, and then nothing may be wrong that is right now, nor any of the places still. So a declaration stays where other code takes it as it is, such as `let n : Int = p.id` or `p.names[0].trim()`. It also stays for a wrong argument if the function uses the parameter, and an optional parameter (`n? : Int`) is always an `Option` in its function. Nor is one proposed where the places need different things, such as two fields that no struct has both of: these are reports of their own. Where each of the places is wrong, the report only says what the declaration is:

```pion
fn find(xs : Array[String], x : String) -> Option[Int] { xs.index_of(x) }

fn after(xs : Array[String]) -> Int { find(xs, "a") + 1 }   // ...; `find` (1:44) returns `Option[Int]`, not `Int` (also at 5:41)

fn at(xs : Array[String]) -> String { xs[find(xs, "b")] }
```

Where a `?` is missing, that is what it says, once for a `let` that lacks it:

```pion
fn next(xs : Array[String]) -> Option[Int] {
  let i = xs.index_of("a")
  if i < xs.length() { Some(i + 1) } else { None }   // ..., or write `?` behind the `Option[Int]` (2:27) (also at 3:31)
}
```

If one of the uses takes the variable as it is, as `i.is_none()` does, the others get a `?` each. If each of several uses of a declaration lacks one, the declaration is right, and the `edits` have a `?` for each:

```pion
struct Row { at : Option[Int] }

fn Row::next(self : Row) -> Option[Int] { Some(self.at + 1) }   // ..., or write `?` behind the `Option[Int]` (3:55); `Row.at` (1:19) is of type `Option[Int]`, not `Int` (also at 5:56)

fn Row::prev(self : Row) -> Option[Int] { Some(self.at - 1) }
```

What to change depends on what is wrong, the one declaration or all its uses:

- A type, function, constant, variant or field that is not there: declare it, or write the name that is meant. A package that is not there: add the `import`.
- `cannot assign to immutable variable`: `let mut x` at its declaration. A parameter is copied first, `let mut n = n`.
- `expects 3 argument(s), found 2`: the fix-it says which one is missing if the types show it. If all calls have one more than the declaration, the declaration may lack a parameter.
- `argument 1 and argument 2 are in each other's place`: swap them.
- `too many positional arguments`: a parameter declared `name~` or `name?` takes its value only as `name=value`.
- `unknown named argument`, `unknown field`: write the name that is meant. The one that has no value because of it is not reported.
- `variant ... expects 2 pattern argument(s), found 1`: a pattern for each, `_` for what is not needed. The names that the missing ones would bind are not reported.
- `enum Result has no variant Some`: the value is another kind than the `match` takes it for, so every arm changes.
- `add #derive(Eq) to P`: `P` is what lacks it, also where a type that holds a `P` is compared.
- `closure body type does not match declared return type`: the last value of the closure is not of the type that it returns, whatever its `return`s give. Without a declared type, the `let` or the call that says what the closure returns is reported. Write a value of that type (`0` for the `None` in `fn(x : Int) -> Int { if x > 1 { return x }; None }`), or change the type and what the `return`s give.
- `P::make is a static method`: it takes no `P`, so it is called by its path. If a field `make` holds a function and that is meant, write `(p.make)()`.

```pion before
struct P {
  n : Int
}

fn P::make() -> P {
  P::{ n: 1 }
}

pub fn main() -> Int {
  let p = P::make()
  p.make().n
}
```

```pion after
struct P {
  n : Int
}

fn P::make() -> P {
  P::{ n: 1 }
}

pub fn main() -> Int {
  let p = P::make()
  P::make().n + p.n
}
```

### E_ARITY_MISMATCH

The number of arguments or type arguments does not match the declaration.

Built-in constructors follow `SPEC.md`: some take no argument (`Array::new()`, `Map::new()`, `StringBuilder::new()`), some take one optional argument (`Bytes::new([len])`, `Channel::new([cap])`), and some require one (`Mutex::new(v)`, `AtomicInt::new(v)`, `Array::with_capacity(cap)`).
A built-in generic type takes its declared number of type arguments, such as one for `Array[T]` and two for `Map[K, V]`.
User-defined `struct` and `enum` types, built-in scalar types (including `Ptr`), and type parameters must also match their declared type parameter count.
When a non-generic type is given extra type arguments (for example `Ptr[Float]`, `Int[String]`, or `Color[Int]`), the compiler emits a machine-applicable edit that removes the extra `[...]` list (`Ptr[Float]` -> `Ptr`).
When a generic type is missing type arguments, no edit is emitted because the compiler does not guess them; supply the type parameters named in the hint.

For a built-in method, count only the arguments inside the parentheses. Supply missing values in the declared order. If an argument is extra, decide which expression belongs in the call and preserve any required side effects in a separate statement. The compiler cannot infer that intent and supplies no automatic edit.

- Use `xs.length()`, `xs.pop()`, `xs.clear()` or `xs.sort()` with no argument. To remove a particular element by index use `xs.remove(i)`.
- Use `xs.push(value)` for one element, `xs.extend(other)` for an array, `xs.swap(i, j)` for two indices and `fixed.fill(value)` for a fixed array.
- Use `m.set(key, value)` to store a value, and `m.get(key)`, `m.contains(key)` or `m.remove(key)` for a single key.
- Supply both bounds to `s.slice(start, end)`, `s.view(start, end)` and `v.subview(start, end)`. To view the whole string or byte buffer use `.as_view()`. Use `s.trim()` or `s.trim(chars=chars)` for trimming.
- Pass one value to a builder's `write_string`, `write_char`, `write_byte`, `write_bytes` or `write_builder`. Use `sb.write_substring(s, start, end)` for a range.
- Use `panic(message)` or `panic()`, `StringBuilder()` with no argument, and `io_println(w, text)` with one text: join several with `+` or write `"\{a} \{b}"`, and an empty line as `io_println(w, "")`. The values after the first used to be ignored.
- Use `n.to_string()` for decimal or `n.to_string(radix=16)` for hexadecimal. Use `m.unlock()` to release a mutex or `m.unlock(value)` to store and release. For an atomic integer use `a.load()`, `a.store(value)` or `a.fetch_add(delta)`.

```pion before
pub fn first(s : String) -> Int {
  s.index_of()
}
```

```pion after
pub fn first(s : String) -> Int {
  s.index_of(",")
}
```

### E_NON_EXHAUSTIVE

A `match` expression does not cover every variant of an `enum` or `Option`/`Result`. Add the missing arms or a wildcard `_ => ...` arm.

```pion before
enum Color {
  Red
  Green
}

pub fn code(c : Color) -> Int {
  match c {
    Red => 1
  }
}
```

```pion after
enum Color {
  Red
  Green
}

pub fn code(c : Color) -> Int {
  match c {
    Red => 1
    Green => 2
  }
}
```

### E_PRIVATE_SYMBOL

A declaration in another package is private and cannot be referenced across package boundaries. Mark the target declaration `pub`.

```pion before
// @pkg dep
fn secret() -> Int {
  42
}

// @pkg app
import "dep"

pub fn main() -> Int {
  dep::secret()
}
```

```pion after
// @pkg dep
pub fn secret() -> Int {
  42
}

// @pkg app
import "dep"

pub fn main() -> Int {
  dep::secret()
}
```

### E_TRAIT_NOT_IMPLEMENTED

A type is used where a trait bound (`[T: Trait]`) or `dyn Trait` is required, but it does not implement that trait. Add an `impl Trait for Type { ... }` block.

```pion before
trait Show {
  fn show(self : Self) -> String
}

struct Item {
  id : Int
}

fn render[T: Show](x : T) -> String {
  x.show()
}

pub fn main() -> String {
  render(Item::{ id: 1 })
}
```

```pion after
trait Show {
  fn show(self : Self) -> String
}

struct Item {
  id : Int
}

impl Show for Item {
  fn show(self : Item) -> String {
    self.id.to_string()
  }
}

fn render[T: Show](x : T) -> String {
  x.show()
}

pub fn main() -> String {
  render(Item::{ id: 1 })
}
```

### E_INT_LITERAL_RANGE

An integer literal does not fit its type's range or bit width; use a wider type or an in-range value.

A decimal literal must lie within the type's range (`Int` is `-2147483648..2147483647`; a unary `-` on the literal makes it negative, and an unsigned literal cannot be negative unless it is zero), a hex one under a `-` too (`-0x80000000` is the `Int` minimum, `-0x1U` is refused), and a hex one without a `-` is a bit pattern whose digits must fit the type's width (32 bits for `Int`). Use a wider type (`9999999999L` is an `Int64`) or a value in range; a decimal `Int` written up to `4294967295` stands for its 32-bit pattern, which the machine edit writes as hex. Any other one gets a `"maybe"` edit that writes it as a number that holds it, unless an `Int` is wanted there: `9999999999L`, or `9999999999.0` where a `Double` is wanted.

```pion before
pub fn hash_seed() -> Int {
  2166136261
}
```

```pion after
pub fn hash_seed() -> Int {
  0x811C9DC5
}
```

### E_TRAIT_METHOD_SIGNATURE

A trait method or its `impl` breaks signature rules (parameter types, `mut`, labels, names, defaults, or receiver).

The receiver is a plain first parameter `self` of type `Self` (in an impl, the target type), and the trait decides which methods have one: an impl names its first parameter `self` exactly when the trait does. An optional value is a later `p? : T` parameter, not `self : Option[Self]`. The fix is by hand (`check --fix` applies no edit for it): rename the impl's first parameter and its uses in the body.

```pion before
trait Take {
  fn take(self : Self, n : Int) -> Int
}

struct S {
  v : Int
}

impl Take for S {
  fn take(value : S, n : Int) -> Int {
    value.v + n
  }
}
```

```pion after
trait Take {
  fn take(self : Self, n : Int) -> Int
}

struct S {
  v : Int
}

impl Take for S {
  fn take(self : S, n : Int) -> Int {
    self.v + n
  }
}
```

### E_AMBIGUOUS_TRAIT_METHOD

A call `x.m(...)`, `T::m(...)` or `Type::m(...)` may mean the `m` of more than one trait.

Impls of several traits give the type an `m`, or several bounds give one to the type parameter. The traits that the file can name count first: those of its own package and of its imports. The error is reported when more than one of them has an `m`, or when none has and more than one trait in the rest of the program does (`SPEC.md` §3.2, **Which trait a call means**). A method call like this used to run the method of the impl that was read first, so another dependency could change which one that was.

- `x.m(...)`: write `Trait::m(x, ...)`, with `mut x` for a `mut self` method. `--fix` writes the trait whose method the call has run so far; if you mean the other one, name that.
- `y |> x.m(...)` gets no edit, since `y` goes to what `x.m(...)` returns: write the call out, `Trait::m(x, ...)(y)`.
- The file cannot name the trait: import its package and write `pkg::Trait::m(x, ...)`.
- In code that `#derive` generates, a field has its `show` (or `write_json`, `read_json`) from two other traits and not from the package the derive takes it from: give the type of the field that one, with a `#derive` of its own or an `impl`.
- `T::m(...)` or `Type::m(...)`, a method without a value to call it on: call it from a function with one bound (`fn zero[T : Zero]() -> T { T::make() }`), or rename one of the methods.

```pion before
struct Pipe {
  bore : Int
  wall : Int
}

trait Inside {
  fn width(self : Self) -> Int
}

trait Outside {
  fn width(self : Self) -> Int
}

impl Inside for Pipe {
  fn width(self : Pipe) -> Int {
    self.bore
  }
}

impl Outside for Pipe {
  fn width(self : Pipe) -> Int {
    self.bore + self.wall * 2
  }
}

fn flow(p : Pipe) -> Int {
  p.width() * 3
}
```

```pion after
struct Pipe {
  bore : Int
  wall : Int
}

trait Inside {
  fn width(self : Self) -> Int
}

trait Outside {
  fn width(self : Self) -> Int
}

impl Inside for Pipe {
  fn width(self : Pipe) -> Int {
    self.bore
  }
}

impl Outside for Pipe {
  fn width(self : Pipe) -> Int {
    self.bore + self.wall * 2
  }
}

fn flow(p : Pipe) -> Int {
  Inside::width(p) * 3
}
```

### E_NOT_SEND

A thread boundary such as `spawn` or `#any_thread` cannot share mutable `!Send` state, and a mutex must keep `!Send` values inside the lock.

`spawn`: the closure captures a mutable or `!Send` local, or reaches a mutable `!Send` top-level `let` through the fns it calls (plain wrappers and local bodied `extern "C" fn`s included). Share through `Mutex::new(...)` / `AtomicInt::new(...)`; `move` transfers an owned value but does not make shared state safe. A private `let` of another package is only `E_PRIVATE_SYMBOL`, whatever it holds.

Mutex: a bare `m.lock()` on a `Mutex[T]` whose `T` is `!Send` (a mutable reference would escape past `unlock()`), or a callback of `with_lock` / `update` / `replace_with` that lets a `!Send` part of the guarded payload out, or puts a `!Send` value in that something outside still holds. Access the payload through `m.with_lock(fn(v) { ... })` / `m.update(fn(v) { ... })`.

- For a computed `spawn` target, pass a named function or a closure whose captures the compiler can check.
- For a plain function-type parameter `f : (...) -> R` used once inside `spawn`, mark it `move f` so callers must pass a named function or a closure capturing only `Send` values.
- For `Mutex::new`, `set` or `unlock(v)`, construct the payload at the call site or use `move` on a uniquely owned local.
  Create an independent payload when the original thread still needs a mutable copy.
- When the message ends in "`x` may be reachable elsewhere: ...", the rest names the call after which `x` is no longer known to have one owner, and why (`SPEC.md` §1, unique ownership after a call):
  - *it returns a `Stmt`, which can hold a pointer made from it*: C may have made a second pointer into the same object. Keep both on one thread, or put both behind one lock: `Mutex::new((move db, move stmt))`. If the function does not need to hand out a pointer, return the data instead.
  - *a pointer made from it can be stored through parameter `out : Array[Stmt]`*: the same through an argument. Pass a container that cannot hold a `Ptr`, or make the call after the value reached its lock.
  - *can store a pointer made from it: `f` can write to the top-level `POOL`*: keep handles out of top-level `let`s, or make the shared one a `Mutex`.
  - *stores it in ...*, *returns it, or a part of it*, *puts a value into it that may be shared*: the function keeps, hands back or fills `x`. Give it a copy, or let it make a new value.
  - *converts it at a `?` with `E::of_src`*: the `?` runs this `#into` function on the error, as a call would. Let it keep only `Send` data of the error (`E::{ code: e.code }`), or take the error apart with `match` in place of `?`. If the function is not the one you mean, the type of the error is not clear before the body is checked: write it (`let r : Result[Int, Src] = ...`). A generic `#into` function that fits by its types is named here even if a bound, or a type parameter that would have to be two types at once, rules it out: use `match`.
  - *passes its address to parameter `dst` of the C function `c_read`*: a C declaration does not say that C lets go of the address. Make the value that crosses the thread after the call, from `Send` data or a copy (`buf.slice(0, buf.length())`).
  - A C import can keep a closure and its captures, even through a local function value or a struct field. Keep a captured handle on its owning thread, or read the `Send` data you need first and capture that instead. A function that is given a handle and gives C any closure counts as keeping the handle: call it when the handle is in its `Mutex`, or let one give C the closure that gets only the data (`fn listen(id : Int) { on_key(fn() { id }) }`).
  - *uses the C function `c_prepare`, which gets more than one pointer, as a value*: C could write one of the pointers to where another points, and what the value is called with is not looked at. Call the function by its name.
  - *gives the C function `c_read` more than one pointer*, *the top-level `SLOT` together with another pointer*, *the C function `c_read` can write a pointer made from it through parameter `dst`*: C could leave the one behind the other address, also behind that of a buffer, a text or memory from `ptr_alloc`, and find it there at a later call. Put the handle into its `Mutex` first, and make the call in a function that the callback calls: `m.with_lock(fn(h) { read(h, 64) })` with `fn read(h : H, n : Int) -> ImmBytes { let b = Bytes::new(n); ignore(c_read(h.p, bytes_data_ptr(b), n)); b.to_imm() }`. `ptr_null()` and `c_fn_ptr(cb)` can be given beside a handle at any time.
  - *writes a pointer to memory with `ptr_write_ptr`*, *takes the address of an array that can hold pointers, or whose type is not clear, with `array_data_ptr`*: C, and whoever else gets the address of that memory, gets every pointer in it. Give C the pointer itself (`c_use(h.p)`), or do this, too, in a function that is called after the handle is in its `Mutex`. For an array of numbers, write its type down: `let a : Array[Int] = pick(xs)`.
  - *gives `dep::link`, which is in another package, more than one pointer*: bodies of other packages are not inspected, and this one could store one pointer where the other points. An `Array`, a `mut` field and a callback with a `Ptr` count as more than one. Make the call after the handle is in its `Mutex`, together with the other one (`let m = Mutex::new((move a, move b))`, then `m.with_lock(fn(t) { dep::link(t.0, t.1) })`); have `dep` offer a function that gets one pointer; or write the function in the package that calls it, where its body is looked at.
  - *gets a place for a pointer, or a function that takes one, from `dep::later`, which is in another package*: `dep` may have a pointer already, and store it where one points that you put there or give that function, or the other way round. Have `dep` keep the array, the `mut` field or the function in a private field, and use it in functions of its own that get one pointer. An array of a type parameter counts, too: write `let a : Array[H] = []` instead of `let a : Array[H] = dep::empty()`.
  - *which is in another package ...*: bodies of other packages are not inspected for unique ownership (only signature rules, `// @pion-fresh`, and the package-level `// @pion-fact * g` header for packages with no top-level `Ptr` state, excluding calls that reach a C import taking a closure per `// @pion-mut-global cb:...` or that run code of the caller's choice, apply). Move the handle or value into a `Mutex` before calling it, pass a copy, or wrap the operation in the same package.
  - *it is the result of `f` ...*: return a value built in `f`, not a field of an argument; copy the field if both are needed. If `f` also stores what it returns, in the guard of an arm above or in a call beside it, store a copy.
  - *has it as a parameter that holds function values*: pass the fields the function needs instead of the whole value, or make the call after the value reached its lock.
  - *passes it to the function value ...*, *a value whose type is not clear*: call a named function, or annotate the type of the local.
  - *it is called on line 12, and a call may share what it holds*: `x` is a function value. The call can have returned a part of what `x` captured, kept its argument, or passed either to a function that stored it, and the type of `x` does not say. Give the lock or the thread a function of its own (`Mutex::new(make())`), or make the call where it goes (`m.with_lock(fn(f) { ... f() ... })`, or in the thread, after `move x`). A closure written in place that captures only `Send` values may be called and sent.
  - *the guard of an earlier arm uses it*: the arms of a `match` take the same value apart, and a guard above stored it, passed it on or put it in a closure before this arm was tried. Let the guard only read it, or give it a copy.
  - *the same statement still uses it after this `move`*: the `move` is in the index or the value of an assignment to a part of `x`, or beside another use of `x` in one expression. Move `x` in a later statement.
  - *was made before the `.await` on line 9*, *is worked out before the `.await`*, *the `.await` on line 7 gave it*: the code that waits, and what answered, may still hold the value (`SPEC.md` §3.8). Hand it over before the wait, or wait for `Send` data and make it after: `let n = load().await`, then `Mutex::new(Dev::{ n: n, xs: [] })`.
  - A bare `Ptr` that is wrapped after it was used is moved into its handle: `Db::{ p: move p }`, or `wrap(move p)`.
- For "cannot use `v` in an `async` closure", the closure may go on after the lock is released. Take what it needs out as `Send` data first (`let n = v[0]`, `let xs = v.to_imm()`), or start it after the callback and lock again after its `.await`.
- For "what follows this `.await` may run after the lock is released" (`Mutex::new([Step::{ go: async fn() -> Unit { tick().await } }])`), and for "it is, or has, an `async` closure" (`v.push(Step::{ ... })` in a callback), callbacks would call the function under the lock, with parts of the guarded value, and it would go on with them later.
  Guard only `Send` data that says what to call (`enum Todo { Save(Int) }`), take that out under the lock, and call the async function after the lock is released.
  Or put in a plain function, written in a callback of the lock, that starts an async closure with `Send` data only: `v.push(Job::{ run: fn(n) { (async fn() -> Unit { tick().await; show(n) })(fn() { () }) } })`.
- For stores out of a lock callback, directly, through a local that is stored outside, or through a function that receives both, store a `Send` field, scalar or immutable snapshot with `Send` elements.
- For a closure that captures a `let mut` variable, or the one of a C-style `for`: all closures that capture it share it, also when its type is `Send`.
  A closure in the guarded value can only use one that is declared in the callback (not `let mut n = 0; m.with_lock(fn(v) { v.f = fn() { n = n + 1 } })`) and that no closure outside the lock uses too (not `KEPT.push(fn() { show(n) })`).
  Let one of them capture a copy (`let at = n; v.f = fn() { show(at) }`) or a variable of its own; what both sides have to see goes into the guarded value or an `AtomicInt`.
  The report also comes for a closure that is passed to a function together with the guarded value, if that can hold functions: the called function could store it there.
  To count or collect in such a closure, declare the variable in the callback and return it: `let sum = m.with_lock(fn(v) { let mut n = 0; v.each(fn(x) { n = n + x }); n })`.
- For a C import that takes a closure, read a `Send` value under the lock before building the closure. For example, use `let n = v.length(); keep(fn() { n })` in place of `keep(fn() { v.length() })`.
  Do the same in a function or a method that is called there, also in the `equal` of a comparison (`b == b`), and in a function that gets into a guarded value, if the report says "here C may get a non-Send value with a closure, and use it past the lock" (`Mutex::new([fn(b) { on_key(fn() { b.id }) }])`): the report names the calls that lead to C.
- For "C may have kept it, with a closure that it was given" (`Mutex::new(make())`, `let b = make(); ch.send(move b)`, `v.a = make()`), the called function gives C a closure over an object, or a pointer beside a closure, and C could still use the object when another thread has it.
  Let the closure capture `Send` data (`fn make() -> Bag { let b = new_bag(); let id = b.id; on_key(fn() { id }); b }`), or make the object that goes to the other thread in a function that gives C no closure.
  Read the data into a `let`, not into a `let mut`: a closure shares such a variable with the code around it.
  The closure may have a name (`let f = fn() { id }; on_key(f)`), but give it to C where it was made: what a closure captures that comes from a parameter, a field, a call or a branch is not known.
  A function that only passes a closure on to C can take it as `move f : () -> Unit`; then its callers can give it only closures over `Send` data.
- For a function that holds part of the guarded value and is passed to a closure that keeps it (`let h = fn(k : () -> Unit) { q.push(k) }; h(fn() { v.clear() })`), the report points at the function that is passed.
  Call `k` in the closure instead of keeping it, or pass a function that captures only `Send` data (`let n = v.length(); h(fn() { show(n) })`).
- For "this closure may be given a function that holds part of a value guarded by a `Mutex`, and keeps that outside the lock": the call may make `k` from the part of the guarded value that it is given (`with_undo(v.a, fn(k) { HOOKS.push(k) })`), and later callbacks may pass any function of theirs to a closure that is in the value (`v.each = fn(k) { HOOKS.push(k) }`).
  Keep only `Send` data outside the lock. A closure in the value can call `k` instead (`v.each = fn(k) { k() }`).
- For "cannot call this function value: it may hold part of a value guarded by a `Mutex`, and may leave it outside the lock" (`let h = reader(v.a); h()`, `with_undo(v.a, fn(k) { run(k) })`), and for part of the guarded value that is passed to such a function (`let f = setter(new_bag()); f(v.a)`): a called function made it, and what it does is not looked at.
  Write the function in the callback (`let h = fn() { v.a.m.length() }; h()`), or call a named one with what it needs (`size(v.a)`).
  One that holds nothing from outside can also be put into the guarded value first (`v.h = h; h()`).
  A closure that is given such a function may call it, with only `Send` arguments and for a `Send` result (`with_undo(v.a, fn(k) { k() })`, `each(v.ns, fn(n, stop) { if n == 0 { stop() } })`), but not pass it on, nor call it in a closure of its own.
  That does not hold for a closure that the callback also calls by itself (`let u = fn(k : () -> Unit) { k() }; with_undo(v.a, u); u(none)`): write a second one for that.
- For part of the guarded value that is passed to a function out of a container, a field or a `let mut` variable made in the callback (`let c = [fn(b) { b.n = 1 }]; KEPT.push(c); refill(); (c[0])(v.a)`), when the report says to call it by its own name: other code can get at that place by now, and may have put a function of its own there.
  It can when a called function was given the place, or a closure that stores in it or returns it (`keep(fn(f) { c.push(f) })`), or when something from outside the callback holds one of these.
  Call the closure by a name (`let f = fn(b) { b.n = 1 }; KEPT.push([f]); f(v.a)`), take it out of a container that no other code gets (`let own = [f]; KEPT.push([f]); (own[0])(v.a)`), or call it before the place is given away (`(c[0])(v.a); KEPT.push(c)`).
  What such a function returns may be an object from outside for the same reason (`v.b = (c[0])()`, "value may be aliased"): the same ways out apply.
- For an object that such a function returned (`let (set, get) = cell(); set(new_bag()); v.b = get()`, "value may be aliased"): once one of them was called, nothing shows any more which of their objects hold which.
  Make the object in the callback, or put the functions into the guarded value before the first call (`v.f = set; v.get = get; set(new_bag()); v.b = get()`).
- For "this function gets into a value guarded by a `Mutex` ..., and is called under the lock: here it may share a non-Send value with `#thread_local` state" (`Mutex::new(Job::{ run: fn(b) { SEEN.push(b) } })`): the function is written outside the lock, and what it is given and what it returns is guarded when it is called.
  Keep only `Send` data in the state (`SEEN_IDS.push(b.id)`), and return a new object instead of one that the state has.
  A called function that puts one in a `mut` argument (`fn reset(mut m : Map[String, Int]) -> Unit { m = CACHE.m }`, with `let mut m = b.m; reset(mut m); b.m = m`) takes it from there, too.
  A named function that gets such an object counts as keeping it when it uses state that could, also if it only reads (`fn size(b : Bag) -> Int { b.m.length() + SEEN.length() }`): pass it the `Send` data that it needs.
  One that may return the object next to one of the state (`fn tag(b : Bag) -> (Bag, Array[Int]) { (b, NUMS) }`) counts as sharing it, also where only the state's part is used (`tag(b).1.push(1)`): let it return `Send` data next to the object, and use the state in a function of its own.
  So does one that is given both and returns an object (`fn add(b : Bag, k : Array[Int]) -> Bag { k.push(1); b }`, with `let r = add(b, COUNT)`): let it use `COUNT` itself.
  So does one that uses any such state and returns a function (`fn setter(b : Bag) -> (Bag) -> Unit { COUNT.push(1); fn(k) { b.kids.push(k) } }`), since the type of a function does not tell what it has: write the closure where it is used.
  A closure that uses the object and a local name of one of the state (`let c = COUNT; let f = fn() { c.push(b.id); b.id = 0 }`) counts as sharing the two, also where it is only called: name the state itself in it (`COUNT.push(b.id)`), or give it only `Send` data of the object (`let n = b.id; let f = fn() { c.push(n) }`).
  An object of the state may get a local name by a plain `let`, a pattern or a `for .. in`, not from an `if`, a `match`, a block or a later assignment (`let c = if b.id > 0 { COUNT } else { [] }`, `c = COUNT`): write `let c = COUNT`, and use it in the branches.
  An object that the function made itself counts as given to it once it is in a variable (`let c = new_bag(); SEEN.push(c)`): write `SEEN.push(new_bag())`, or let a function that gets only `Send` data make the object and keep it (`fn keep_new(id : Int) -> Unit { let c = new_bag(); c.id = id; SEEN.push(c) }`).
  Where the report points at a comparison (`==`, `!=`, `contains`, `index_of`), an `Eq::equal` of your own runs there and keeps one side: compare `Send` parts (`a.id == b.id`), or derive `Eq` instead of writing it.
  Where it points at a call with an argument for an `into` parameter, or at a `?`, an `#into` converter runs there and keeps what it converts: let it keep only `Send` data.
- For "`usr` calls `base::Sink::put` of a `dyn` value, and what that gets or returns is guarded by a `Mutex` or goes to another thread: this impl may share it with ...": the package `usr` runs the method under a lock, or gives what it makes to a `Mutex`, a `Channel` or a thread, and does not know this impl.
  The report is at the method of the impl, or at the `import` that brings the impl in, and it comes for every impl of the trait, also for a type that never gets to `usr`.
  Keep only `Send` data in the state (`SEEN_IDS.push(b.id)`), return a new object instead of one that the state has, or guard the state with a `Mutex` as well.
  Where the method gives C a closure, read the data first and let the closure capture only that (`let id = b.id; on_key(fn() { id })`).
  An impl that needs such state and is never used by `usr` can implement a trait of its own.
- For "`usr` calls `base::Job::run` of a `dyn` value on another thread: this impl uses ...": the same for code that another thread runs, and state that only one thread may use.
  Guard the state with a `Mutex`, count in an `AtomicInt`, or make it immutable; `#thread_local` state is legal there, since each thread has its own.
- For "this function is passed to a `move` parameter (line 12), and may get into a value guarded by a `Mutex` there" (`on_bag(fn(b) { SEEN.push(b) })`, with `fn on_bag(move f : (Bag) -> Unit)`): what `on_bag` does with the function is not looked at, so it is checked like one that is given to `Mutex::new`, and the same ways out apply.
  If `on_bag` only calls the function, on the thread that passes it, declare the parameter without `move`.
- For "what this function returns may get into a value guarded by a `Mutex`, which has the function, but may also be held outside the lock" (`v.make = fn() { let b = new_bag(); LAST.push(b); b }`): return an object that nothing else has, and keep only `Send` data of it outside (`LAST_ID.store(b.id)`).
  All that one closure returns counts as one object, so `let f = fn() { new_bag() }; v.make = f; out.m = f().m` is reported too: use `new_bag().m` for the store outside.
  So is a closure that returns what a function value returned (`let mk = new_bag; v.make = fn() { mk() }`): call the function by its name.
- For a closure from the callback of an outer lock that is given part of an inner lock's value and stores something in it (`outer.with_lock(fn(v) { let h = fn(b) { b.m = ... }; inner.with_lock(fn(w) { h(w) }) })`), write it in the inner callback.
- For a store into a parameter of a closure (`o.with(fn(b) { b.m = v })`), the report points at the stored value, and names the lock and the call that may pass an object from outside it.
  Store `Send` data there (`b.count = v.length()`, `b.names = v.to_imm()`, or entry by entry when the elements are `Send`), or take the value out of the lock first (`let old = m.replace(Map::new()); o.with(fn(b) { b.m = old })`).
  If the closure is meant for parts of the guarded value, pass the call only parts of it and new objects: move an unrelated outside argument, such as a counter array, into the closure as a capture, and give a call without any argument the guarded object it works on.
  If the function also iterates over a mutable top-level `let`, use one that does not.
  If another closure given to the same call returns a top-level object, let it return part of the guarded value or a new object.
  For a value that holds the closure and the object it runs on (`let r = Run::{ b: v.b, f: fn(b) { b.m = v.a.m } }; r.go()`), give the object to the call (`v.b.with(fn(b) { b.m = v.a.m })`).
- For a store into what a function returns (`let b = cached(); b.m = v`), where that function reaches a mutable top-level `let` or `#thread_local` that can hold such an object, make a new object in the callback (`let b = Bag::{ m: v }`), or store only `Send` data in the result.
- For a store into what a function value returns (`let make = new_bag; make().m = v`), call the function by its name, or use a closure written in the callback (`let make = fn() { new_bag() }`).
- For "cannot store an object that this call returns, puts in a `mut` argument or passes to a closure in a value guarded by a `Mutex`" (`v.a = cached()`), the called function reaches a mutable top-level `let` or `#thread_local` that has such an object, and code outside the lock could still use that one.
  Call a function that makes a new object and does not reach such state (`v.a = new_bag()`), and fill the object with `Send` data from the state: `let c = cached(); for k in c.m.keys() { v.a.m.set(k, c.m.get(k).unwrap_or(0)) }`.
- For "which could share an object with it past the lock", the called function gets a part of the guarded value that can take in an object of such state (`fn fill(xs : Array[Leaf]) { xs.push(CFG.leaf) }`, `fill(v)`).
  Read the state first, and pass the function the `Send` data that it needs.
- For "this call may store this non-Send value in one guarded by a `Mutex`", the reported argument comes from outside the lock, and the call could leave it in the part of the guarded value that it is also given.
  When the argument is a function value or holds one (`apply(v.a, make_sink(o))`, `v.a.with(hook)`), pass a closure written in the callback that does the work with `Send` data (`v.a.with(fn(b) { b.count = n })`), or call the named function in one (`v.a.with(fn(b) { show(b) })`).
  To keep a function in the guarded value, assign it in the callback itself (`v.hook = fn(b) { ... }`), not through a helper that also gets `v`.
  If the type of the guarded value holds a function, this is also said of a call that makes an object in which a closure then puts what it is given (`fn(b) { let row = new_row(); row.items.push(b) }`): make the object in the closure itself (`Row::{ items: [] }`), or use a loop instead of the closure.
- For a guarded value passed along with a function value, a `dyn Trait` value or a struct that holds one, keep that value outside the call: call the function on what the callback returns, or take the payload out with `replace` first.
- For a comparison (`v.a == o`, `v.xs.contains(o)`) of a type that has an `Eq::equal` of your own somewhere inside: that function gets both sides and could keep one in the other, so compare `Send` parts (`v.a.id == o.id`), derive `Eq` instead of writing it, or compare with a new object made in the callback.
- For a conversion of part of the guarded value (`show(v.a)` with `fn show(into r : RowId)`, or `load(v)?` where the error has a part of it), the report names the `#into` converter that runs there: let it keep only `Send` data, or convert `Send` data (`show(RowId::{ n: v.a.id })`).
- For a report that ends in "when this code runs again", the place (`c`, `t.f`, `xs[i]`) refers to another object by the next round of the loop or the next call of the closure (`for .. { c.m = v; c = o }`).
  Give the place only new objects or parts of the guarded value (`for .. { let c = Bag::new(); c.m = v }`), or use one variable for the object made in the callback and another for the outside one.
  A repeating body (loop or closure) is checked without relying on statement order inside the body, so reusing the same variable for both a guarded value and an outside object in one loop or closure (`for .. { let mut c = Bag::new(); c.m = v; c = o }`, or `let k = fn() { c.m = v; c = o }; k()`) is reported: use a separate variable for each, or write a single-use body in place.
- For a function kept in the guarded value (`m.with_lock(fn(v) { (v.hook)(o) })`), pass it part of the same guarded value, `Send` data or a new object, or keep the function outside the payload and call it off the lock.
- To work on the whole payload off the lock, take it out: `let old = m.replace([])`, or `m.replace_with(fn(v) { ([], v) })` when the decision needs the payload.
- For stores into the guarded value, build the new element inside the callback, or `move` a uniquely owned local made before it (`m.with_lock(fn(v) { v.set(k, move xs) })`: the callback runs once). A plain function parameter is never known to be uniquely owned, since the caller may keep it: declare it `move xs : T`, which every caller then has to satisfy, or store `xs.copy()` when its elements are `Send` and immutable, or a new value built from its `Send` parts. An element of another mutex's payload must be taken out of that mutex first, or copied by building a new value from its `Send` parts.
- For a value that stays shared outside, such as a file handle with `mut` fields kept both by its owner and inside the guarded value, keep one owner: guard the handle itself and let everyone go through the mutex, or open a second one for the guarded side.
- For a generic function that stores its type parameter (`fn emit[T](self : Queue[T], v : T) { self.q.with_lock(fn(q) { q.push(v) }) }`), declare `move v : T` and store `move v`, or do the store in a function where `T` is a concrete `Send` type: a type parameter by itself proves neither `Send` nor sole ownership, as for `Channel::send`. Taking values out can stay generic (`self.q.replace([])`).
- For `helper(v, other)` where `other` could end up inside `v` (or `v` inside `other`) by type, pass only the `Send` data the helper needs, or let it return a `Send` result and store that yourself.
  The same goes for one argument that holds both (`helper((v, other))`, `helper(Pair::{ a: v, b: other })`), also when the helper only reads it.
- For a store into an object that an earlier call was given (`keep(t); t.m = v`, `link(t, other); t.m = v`), where that call may have kept the object or put it in one from outside, make the object after the call, store before the call only `Send` data in it, or let the call have an object of its own.
- For a function parameter `f` called with the guarded value (`m.with_lock(fn(v) { f(v) })`), or passed as the callback itself (`m.with_lock(f)`), call a named function in a closure literal (`m.with_lock(fn(v) { helper(v) })`), or use a trait-bounded type parameter instead of a function value or `dyn Trait`. `m.with_lock(f)` stays legal when the payload is `Send`.
- For a trait method or `==` that keeps its argument in a mutable top-level `let` or `#thread_local`, reported where a generic function is used with that type ("cannot use this type here"), keep a `Send` snapshot there instead.
  For one that returns an object from there, or puts it in a `mut` argument, make a new object with the same `Send` data.
  The generic function locks, or passes a function that calls the method to a `move` parameter; one that does so in the default value of a parameter can also be given another value for it.
  The report names it. It may also be the `#into` converter of an argument or of a `?`, or, as `Eq::equal`, a generic `impl Eq` that the comparison runs, or that a derived `Eq` needs for the field that the report points at.
- For "across a thread boundary in `f` ..., instantiated here", the same `f` starts a thread, or puts a function into a `Mutex` or a `Channel`, that calls a trait method of the type used here, and the method reaches the state that the report names: guard that state, or use a type whose method does not reach it.
- For a function that keeps its argument in a mutable top-level `let`, keep a `Send` snapshot there instead.
- For a generic channel sender or mutex writer, perform the transfer where the payload type is known to be `Send` or use a payload that is independently proven to be uniquely owned. If the type argument contains a `Strong` or `Weak`, keep it on its original thread and pass plain data such as an ID to the generic call.
- For a value derived from a mutable `#thread_local` binding, compute `Send` data before the transfer or read the binding on the receiving thread. A copy (`NUMS.copy()`, or `x.copy()` after `if cached() is Some(x)`) counts as derived: put plain data in an array made here, `let xs : Array[Int] = []; xs.extend(NUMS)`.
  `move` does not help there, since the binding still has the object.
  What a call makes counts as derived as well when it is given a function that shares an object, which it gets or returns, with the binding (`let b = call(fn() { let k = new_bag(); SEEN.push(k); k })`): the call may run that function and return the object.
  Whether it does is not looked at, so this also holds where the call only keeps the function, or returns something else, such as the numbers that it read.
  A constructor or a built-in function that only keeps it does not count (`Some(f)`, `Map([("a", f)])`): a thread that gets `f` and calls it uses `#thread_local` state of its own.
  Let the function keep only `Send` data (`SEEN_IDS.push(k.id)`), or pass on a `Send` copy of the result (`ids.to_imm()`).
  For what a callback of `update` or `replace_with` returns, the report is "value may be aliased", and the same goes for an object that anything else outside the lock has.
  A function written there that uses an object from around the callback has one too: move that object in first, `m.update(fn(_v) { let y = move b; Some(fn() { y.n }) })`.
  For a local moved into a lock callback (`let x = cached(); m.with_lock(fn(v) { let y = move x; y.kids.push(v.a) })`), use a new object and fill it with `Send` data: `let c = new_bag(); for k in x.m.keys() { c.m.set(k, x.m.get(k).unwrap_or(0)) }`.

`pionc check --fix` can migrate a nonempty same-block pair on a stable path, with the `let v = m.lock()` and `m.unlock(...)` statements each on its own line.
It keeps the body and trailing comments, uses `update` for `unlock(value)`, and can return one simple `Send` binding through `with_lock` for `unlock()`.
Use `--include-tests` for test files. Nested pairs are eligible inside out.

When no edit is offered, keep early exits in the caller by returning a decision or a `Result` from the callback.
Copy an in-out parameter to a local before capturing it, and write back a returned value after the call.
For several outputs, return a tuple of `Send` values. For mutable data, finish using it under the lock or return an immutable snapshot such as `v.to_imm()`.
Annotate bindings that rely on later uses for inference (e.g. `let x : Option[Int] = None`), and separate interleaved locks by hand after checking their acquisition order.
Resolve syntax errors and other machine edits in the file first.
Keep each mutable payload under its own lock. Avoid returning another lock's payload from `update` or passing it to `unlock`.
Other errors and `"maybe"` suggestions can coexist with a fix if the entire package retains the same unrelated diagnostics, including their counts.
When only edited files fail the preview, the checker restores them and rechecks the remaining edits once.
Changes to diagnostics in unedited files or without a file, or a failed recheck, cancel the batch.

`#any_thread` `extern "C" fn`: its parameters and return value must be `Send`, and it must not reach a mutable `!Send` top-level `let`, directly or through any fn or export it calls (unmarked ones included). Keep such state in `Mutex` / `AtomicInt` / `#thread_local`; `move` does not apply. An unmarked bodied `extern "C" fn` has no static entry check of its own (its host must follow the runtime threading contract), but its body is still traced whenever a `spawn` or an `#any_thread` fn reaches it. The one runtime hazard is a second thread entering Pion concurrently while the runtime is still in single-threaded mode, regardless of global types (even if every global uses `Mutex`). Use one of three patterns: `pion_scope_spawn` (`scope`/`spawn`); mark the exported function that spawns the thread with `#any_thread` (marking only the worker entry is not enough and still aborts); or call `pion_enter_mt()` on the thread currently running Pion before spawning the thread. Switching is one-way: the process remains in multi-threaded mode permanently, and any other thread that subsequently touches an unlocked mutable `!Send` global aborts.

`move` parameter: `fn commit(m : Mutex[Bytes], move v : Bytes)` takes a `Send` value, a freshly constructed one, or `move x` of a uniquely owned local, like `Mutex::new`. Build the value in the call, or stop using other names for it before `move x`. For a method whose first parameter is `move`, a dot-call checks the receiver the same way: write `Type::m(move x)`, `Trait::m(move x)`, or `(move x).m(...)`, or call it on a freshly created value (`move x.m()` does not parse as moving `x`). A value holding a `Strong` / `Weak` is refused even when fresh. For a `move f : (A) -> R` parameter, capture only `Send` values, and keep nothing in `#thread_local` state that the function is given or returns, unless it is `Send`: the function may be called under a lock.

`Strong[T]` / `Weak[T]` belong to one thread: rejected in `spawn`, `Channel`, `Mutex`, and top-level `let` (`move` or not), and in packages using them so are closures, `dyn Trait`, and generic values unless a literal closure captures none.

```pion before
pub fn run(world : World) -> Unit {
  let mut count = 0
  scope(world, fn(s) {
    spawn(s, fn() {
      let _ = count
    })
  })
}
```

```pion after
pub fn run(world : World) -> Unit {
  let count = Mutex::new(0)
  scope(world, fn(s) {
    spawn(s, fn() {
      let _ = count.with_lock(fn(v) { v })
    })
  })
}
```

### E_SCOPE_ESCAPE

A `Scope` is only valid until its `scope(world, fn(s) { ... })` callback returns, so it can be passed down but not stored, returned, or captured by a closure that may run later.

Parameters, immutable locals, `Option[Scope]`, tuples and callbacks such as `(Scope, Int) -> Unit` are fine. What to write instead:

- A field, `enum` payload, top-level `let`, container (`Array[Scope]`, `Mutex[Scope]`, `Result[Scope, E]`) or generic argument (`Box[Scope]`, `id(s)`): pass the `Scope` as a parameter to the functions that spawn. To let a long-lived object start work, give it a `Channel` that a loop inside the `scope` callback reads and spawns from.
- A function or closure returning a `Scope`: take the work as a callback `(Scope) -> Unit`, or spawn before returning.
- `let mut s2 = s`: use `let`, and choose between scopes with an `if` / `match` expression. A `mut` or `move` parameter: drop the modifier.
- A spawned closure capturing a `Scope` other than the one it is spawned on: spawn it on that `Scope`, or open a new `scope(world, fn(s2) { ... })` inside it. Capturing its own (`spawn(s, fn() { while true { ...; spawn(s, ...) } })`, an accept loop) is fine.
- Another closure capturing a `Scope` (`let start = fn() { spawn(s, ...) }`, a callback argument): make it a named function or a closure that takes `s : Scope` and pass `s` at the call, or use a `for` loop. The callback literal of a nested `scope(...)` may use the outer `Scope`.
- `async` code: a wait may resume after the `scope` callback has returned, so an `async fn` or `async` closure neither takes nor returns a `Scope`, an `async` callback is not given one, and none is held across `.await`. Open the `scope` between two waits, or do the scoped work in a plain function.

```pion before
pub fn run(world : World) -> Unit {
  scope(world, fn(s) {
    let start = fn(n : Int) { spawn(s, fn() { let _ = n }) }
    start(1)
    start(2)
  })
}
```

```pion after
pub fn run(world : World) -> Unit {
  scope(world, fn(s) {
    let start = fn(s : Scope, n : Int) { spawn(s, fn() { let _ = n }) }
    start(s, 1)
    start(s, 2)
  })
}
```

### E_USE_AFTER_MOVE

A local is used after `move` gave its value away, so another thread or owner may already be changing it. What to write instead:

- A later statement, or a later pass of a loop, uses it: make that use first, or give each side a value of its own.
- An argument moves the function value that is called (`g(eat(move g))`): the call comes after its arguments. Give the argument a function value of its own.
- `move` is on a plain argument, which nothing takes over: leave it out.
- The guard of a `match` arm moves a part of the value, and an arm below uses it, under any name (`Some(b) if eat(move b) => ..; Some(c) => c.n`): the guard ran before that arm was tried. Move it in the body of an arm (`Some(b) => if fits(b) { eat(move b) } else { b.n }`).

```pion before
struct Bag { mut n : Int }

fn count(b : Bag) -> (Int) -> Int { fn(k) { b.n = b.n + k; b.n } }

pub fn run(ch : Channel[(Int) -> Int]) -> Int {
  let g = count(Bag::{ n: 0 })
  g(if ch.send(move g) { 1 } else { 0 })
}
```

```pion after
struct Bag { mut n : Int }

fn count(b : Bag) -> (Int) -> Int { fn(k) { b.n = b.n + k; b.n } }

pub fn run(ch : Channel[(Int) -> Int]) -> Int {
  let g = count(Bag::{ n: 0 })
  let h = count(Bag::{ n: 0 })
  g(if ch.send(move h) { 1 } else { 0 })
}
```

### E_ASYNC

A rule of `async` code is broken: the message names the rule, and the fix-it says what to write.

The rules are `SPEC.md` §3.8; `docs/async-await.md` has them by example.

- A call lacks its `.await`: write `f(a).await`. Code that does not wait passes the callback instead, `f(a, fn(r) { ... })`, or `f(a, fn() { ... })` where there is no result. The callback goes after the last argument that has to be given, before those with a default or a label.
- `.await` stands in a plain function or closure, or in a `match` guard: make the function or closure `async`, or wait outside it and use the result there. A `test` block and an event handler stay plain and start the part that waits: `(async fn() -> Unit { ... })(fn() { })`.
- What is awaited is no async call. A function whose callback is not marked `async`, and a function value from a parameter, a field or a `let mut`, are awaited through a closure that takes the callback: `(fn(k) { old_style(a, k) }).await`. Such a closure returns `Unit`; what it would return goes to `k`.
- A field is called `await`: `x.await` always waits, so the field needs another name.
- More than 1,000 waits follow one another in one body: move some of them to an `async fn` of their own, and await that.
- A declaration cannot be `async` as it is. An `async fn`, and a function with an `async` callback, take no `mut` parameter: return the new value, or pass a struct with `mut` fields. A function with an `async` callback returns `Unit`, has one such callback, and uses it in its body, but in no default. `main` is a plain function, and starts async code with a callback.
- A `#try` enum has another shape than `?` can use: first the success, with at most one value, then at least one more variant, none of which mentions a type parameter of the first.

```pion before
async fn load(n : Int) -> Int {
  n + 1
}

pub async fn total(n : Int) -> Int {
  let a = load(n)
  a * 2
}
```

```pion after
async fn load(n : Int) -> Int {
  n + 1
}

pub async fn total(n : Int) -> Int {
  let a = load(n).await
  a * 2
}
```

```pion before
async fn load(n : Int) -> Int {
  n + 1
}

pub async fn first(m : Mutex[Array[Int]]) -> Int {
  m.with_lock(fn(v) { load(v.length()).await })
}
```

```pion after
async fn load(n : Int) -> Int {
  n + 1
}

pub async fn first(m : Mutex[Array[Int]]) -> Int {
  let n = m.with_lock(fn(v) { v.length() })
  load(n).await
}
```

```pion before
struct Api {
  get : (String, (Int) -> Unit) -> Unit
}

pub async fn size(api : Api) -> Int {
  (api.get)("/size").await
}
```

```pion after
struct Api {
  get : (String, (Int) -> Unit) -> Unit
}

pub async fn size(api : Api) -> Int {
  (fn(k) { (api.get)("/size", k) }).await
}
```

### E_UNHANDLED_RESULT

A `Result[T, E]` value is silently discarded as a statement. Handle it with `match` or `?`, or explicitly discard it with `let _ = ...` (`{ let _ = ... }` in a `match` arm without braces). `--fix` leaves it alone: inserting `let _ = ` would hide an error that nobody has looked at, and with a `?` the function ends there if there is one.

A dropped `#try` enum is reported too: add `?` where the function returns the same enum, or `match` it. It carries no `let _ = ` edit.

```pion before
fn parse(s : String) -> Result[Int, String] {
  Ok(s.length())
}

pub fn main() -> Int {
  parse("ok")
  0
}
```

```pion after
fn parse(s : String) -> Result[Int, String] {
  Ok(s.length())
}

pub fn main() -> Int {
  let _ = parse("ok")
  0
}
```

### E_CAPABILITY_MISSING

Calling an IO builtin or `World`-gated function without a `World` capability in scope. Add `world : World` to the enclosing function's parameters and pass it explicitly.

```pion before
pub fn greet() -> Unit {
  io_println("hello")
}
```

```pion after
pub fn greet(world : World) -> Unit {
  io_println(world, "hello")
}
```

### E_PREBUILT_SELECT

No such `[prebuilt.*]` here.

The library has none of that name, or none for this target (the message lists what it has as `<name>.<target>`; `default` is chosen when the program says nothing); `[link.dep.<pkg>]` names a package the program does not use; packages tested in one run choose differently; the archive has a dynamic library for iOS; two binaries bring different files of one name; another program in the output directory uses another version of a file; or a library has the name of the output, which needs another one.

Pick a name the library lists, or turn it off for the one target, with the lines the message ends in, and link the system's library there. Only the `pion.toml` of the program decides. Two targets or programs whose files differ need a directory each (`-o`, `--out-dir`).

```toml before
[link.dep.sqlite]
prebuilt = "ful"
```

```toml after
[link.dep.sqlite]
prebuilt = "full"

[link.dep.sqlite.rv64]
prebuilt = "none"
```

### E_PREBUILT_FETCH

Prebuilt not downloaded or verified.

The message says which step: `curl` or `tar` missing, the network or the address, `--offline` without a cached copy, a SHA-256 that differs (the real one is printed), an archive that is cut off or damaged inside though its SHA-256 is right (whoever publishes it has to make it anew), one over the size limit (`PION_PREBUILT_MAX_MB`, 512 by default) or with a path or link that leaves it, an `objects` entry the archive does not have (its files are listed), a dynamic library without a plain SONAME or an `@rpath/` install name, which would run on this machine only, or a file beside the output that `pionc` did not put there (or that was changed since, when the library is now another): move or remove it.

A download that breaks off goes on by itself, and once it is given up, with the next build. Where the address cannot be reached at all, or only slowly, load from a mirror: `PION_PREBUILT_MIRROR` stands in place of the `https://` of every address, and the SHA-256 is compared all the same.

```sh
export PION_PREBUILT_MIRROR=https://files.example/                # asks https://files.example/github.com/...
export PION_PREBUILT_MIRROR=https://proxy.example/https://        # asks https://proxy.example/https://github.com/...
export PION_PREBUILT_MIRROR=file:///srv/mirror/                   # reads /srv/mirror/github.com/...
```

After any other failure nothing is kept, so building again retries. On a different SHA-256, find out why the file changed before you update `sha256`.

### E_EXTERNAL_NATIVE_DENIED

An external (`git` or registry) dependency has native settings, an `extern "C" fn`, or an ambient file I/O builtin (`fs_mmap_ro` / `fs_write_atomic_bytes`), and the root `pion.toml` `[native] allow_deps` does not list it.

Native settings are `[link*]`, `[link.dep.*]`, `[prebuilt.*]`, and `[link.test*]` in test/lint/fetch/add loads. Inline `test {}` and `bench {}` blocks inside production source files also count as references, so test-only calls should live in `*_test.pion`. Only the root package (or root workspace) manifest may grant native dependency authorization; `[native] allow_deps` entries inside transitive dependencies or workspace member manifests are ignored, and wildcards (`*`) are rejected. Review the dependency's native code and add its exact canonical `[package].name` (or, when multiple external sources declare the same package name, conflict with a higher-precedence binding, or a workspace member manifest is unreadable, a source-qualified `"<pkg>@<url>"`, `"<pkg>@<url>#<subdir>"`, or `"<pkg>@path:<abs_dir>"` entry; qualified entries override a bare entry for the same `<pkg>`) to `[native] allow_deps` in root `pion.toml`, whose path the message ends with (`std/*`, workspace members, and non-external local `path` dependencies are allowed without listing). Bare names bind direct root/member git/registry declarations before local names (`path`, `std`, and member/root package names) and before `pion.lock`, so changing a direct dependency URL/subdir continues to work while a transitive dependency moving away from `pion.lock` requires `pionc update` or a source-qualified entry. On first use with no `pion.lock`, an unambiguous single external source is trusted. Source-qualified entries bind the repository origin and subdirectory only; they do not verify that a pinned `rev` is reachable from a branch or tag on the remote (a `rev` fetchable under the same repository URL is accepted, so anyone who can open a pull request on that repository can supply that `rev`).

```toml before
[dependencies]
ext_c = { git = "https://example.com/ext_c.git", rev = "0123456789abcdef0123456789abcdef01234567" }
```

```toml after
[dependencies]
ext_c = { git = "https://example.com/ext_c.git", rev = "0123456789abcdef0123456789abcdef01234567" }

[native]
allow_deps = ["ext_c"]
```

### E_UNSAFE_REQUIRED

The operation requires an unsafe context under the default `"deny"` policy.
Check its preconditions, then place the operation in an explicit `unsafe { ... }` block.
A bare `Ptr` parameter requires an `unsafe fn` declaration and guarded callers, or a nominal wrapper that encapsulates the pointer. For a closure with a bare pointer parameter, use a nominal wrapper or an unsafe named function.
Warn mode reports `W_UNSAFE_REQUIRED` for the same cases.

### E_UNSAFE_FORBIDDEN

The file prohibits unsafe declarations and operations with `#![forbid_unsafe]` or the package's `[unsafe]` policy.
Call a safe API that establishes the operation's preconditions.

### E_UNSAFE_FN_VALUE

The function's unsafe call contract cannot be represented by an ordinary function type.
Call it directly within an unsafe context, or provide a closure that establishes the preconditions and explicitly wraps the call.

### E_NO_IO_VIOLATION

A `#no_io` / `#render_thread` function or closure inside it accepts `World` or calls a `World`-gated or filesystem IO operation.

Every function, method, `impl` method, bodied `extern "C" fn`, `test`/`bench`, and top-level `let` initializer marked `#no_io` / `#render_thread` (or inside a `#![no_io]` / `#![render_thread]` file or a `[no_io] enabled = true` package) counts as one, and forbidden operations include `fs_mmap_ro` and `fs_write_atomic_bytes`. Keep render-thread functions pure and offload IO to a worker thread via `Channel`.

```pion before
#no_io
pub fn draw(world : World) -> Unit {
  io_println(world, "frame")
}
```

```pion after
#no_io
pub fn draw(width : Int) -> Int {
  width * 2
}
```

### E_RESERVED_RUNTIME_SYM

An `extern "C" fn` or `#wasm_import("pion_rt", ...)` binds or exports a reserved `libpionrt.a` runtime symbol.

Reserved symbols cover World/OS I/O, clock, RC, managed allocation, concurrency, TLS, and raw string helpers (`pion_world_*`, `pion_tcp_*`, `pion_poll_*`, `pion_rc_*`, `pion_alloc`, `pion_alloc_uninit`, `pion_str_from_cstr`, ...). Use `World` builtins, `std/*`, `ptr_alloc`/`ptr_free`, `cstr_to_str(ptr)` (for NUL-terminated C strings) or `bytes_from_ptr(ptr, len).to_string()` (for length-delimited buffers), or native concurrency instead (`pion_rt_trim`, `pion_ptr_alloc`, and `pion_ptr_free` stay allowed).

Reserved symbols include `pion_world_*`, `pion_tcp_*`, `pion_poll_*`, `pion_sleep_ms`, `pion_fs_mmap_ro`, `pion_fs_write_atomic_bytes`, `pion_clock_monotonic_us`, `pion_rc_*`, `pion_destroy_obj`, `pion_alloc`, `pion_alloc_uninit`, `pion_str_from_cstr`, `pion_tl_*`, `pion_enter_mt`, `pion_once_call`, `pion_cur_tid`, `pion_mt_flag`, `pion_scope_*`, `pion_spawn*`, `pion_mutex_*`, `pion_chan_*`, `pion_vmap_*`, `__pion_wide_enum_rc_ptr`, `__pion_wide_box_enum_*`, `__pion_opt8_box`, `pion_enum_u_*`, `pion_enum_b_*`, `pion_ops_slots_*`, `pion_ops_wide_*`, `pion_freeze_slots_*`, `pion_freeze_wide_*`, `pion_drop_slots_*`, `pion_drop_wide_*`, `pion_drop_dyn`, `pion_drop_opt_obj`, `pion_drop_res_ok`, and `pion_drop_res_err`. Migration for the compiler-synthesized wide-enum helper and enum header symbols: rename custom `extern "C"` exports/bindings together with their matching C host symbols, or use normal Pion enum construction/matching instead of referencing internal helpers (`--entry-symbol` likewise rejects `__pion_wide_enum_rc_ptr`, `__pion_opt8_box`, `__pion_wide_box_enum_*`, `pion_enum_u_*`, `pion_enum_b_*`, and `pion_vmap_*`; choose a non-reserved C identifier). Public runtime contracts (`pion_rt_trim`, `pion_ptr_alloc`, `pion_ptr_free`) and package C stub namespaces (`pion_cli_*`, `pion_fs_std_*`, `pion_os_*`, `pion_proc_*`, `pion_tls_*`, `pion_term_*`, `pion_dial_*`, `pion_udp_*`, `pion_ioerr_*`, `pion_fs_cpath`) remain allowed. Custom `#wasm_import("<host_mod>", ...)` namespaces outside `"pion_rt"` also remain allowed.

```pion before
extern "C" fn bypass(w : Ptr, s : Ptr) -> Unit = "pion_world_println"

pub fn main() -> Unit {
  bypass(ptr_null(), "hi".as_cstr())
}
```

```pion after
pub fn main(w : World) -> Unit {
  io_println(w, "hi")
}
```

### E_TEST_PARAMS

A `test` or `bench` block's parameter list is something other than exactly one `World` parameter (for example `()`, two parameters, or a non-`World` type). Drop the list, or take the test binary's `World` with `(w : World)`; the `"maybe"` edit rewrites the list to that form.

```pion before
test "reads input" (path : String) {
  debug_assert(path.length() > 0)
}
```

```pion after
test "reads input" (w : World) {
  io_println(w, "ok")
}
```

### E_MISSING_TYPE

A top-level function omits its return type annotation `-> T` (or an empty collection cannot have its element type inferred). Add the explicit type annotation.

The edit writes the type that the body shows, with what `return` and `?` hand back. For `let v = parse(s)?` and `v + 1` at the end that is `-> Result[Int, String]`: write `Ok(v + 1)` as well, or handle the error with `match` and return an `Int`.

It is also emitted when an implicit `#into` conversion leaves a type parameter of the converter open: with `#into fn End::absorb[T](v : T) -> End`, nothing in `read(None)` says what `T` is, as in the written call `read(End::absorb(None))`. There is no automatic edit, because the type is not in the program. Say it at the value: `read(None as Option[Int])`.

An `async` closure without `-> R` has to show every part of what it gives, both halves of a `Result` too: `async fn() { Ok(1) }` needs `-> Result[Int, String]`. An awaited literal says it at its callback: `(fn(k : (Option[Int]) -> Unit) { k(None) }).await`.

```pion before
fn double(x : Int) {
  x * 2
}

pub fn main() -> Int {
  double(21)
}
```

```pion after
fn double(x : Int) -> Int {
  x * 2
}

pub fn main() -> Int {
  double(21)
}
```

It is also reported where a value is used at a known type but a container inside it (`[]`, `[None]`, `Map([])`) was created without a known element type. The storage is already laid out by then, so give the container its type where it is created and use that binding:

```pion before
fn names() -> Array[String] {
  let make = fn() { [] }
  make()
}
```

```pion after
fn names() -> Array[String] {
  let make = fn() {
    let empty : Array[String] = []
    empty
  }
  make()
}
```

An operation on an element (`xs[0] + xs[1]`, `xs[0].name`, `xs[0].to_string()`) needs the element type at that point, so it is reported there when only a later line would show it: annotate the container.

An `Option` or `Result` whose missing type parameter nothing fixes (`None`, `Option::None`, `Ok(1)`, `Err("e")`, `(None, 1)`, `Some(None)`, `Some(Ok(1))`, `Ok(None)`, `[None]`, `Map([(k, None)])`, or an unannotated closure/callback returning `None`, `Ok(x)`, or `Err(e)`, including when discarded in a `Unit` closure or via `Some(None)?` / `Ok(None)?`) is reported directly with `E_MISSING_TYPE`. Write the missing type where the context fixes it:

- Binding: `let x : Option[Int] = None` (or `None as Option[Int]`), `let r : Result[Int, String] = Ok(1)` (or `Ok(1) as Result[Int, String]` / `Err("e") as Result[Int, String]`).
- Discarded value or `Unit` closure: `let _ : Option[Int] = None` (including inside `fn() -> Unit { let _ : Option[Int] = None }` or before an early `return ()`).
- Function, closure, or callback return: `fn() -> Option[Int] { None }`, `fn() -> Result[Int, String] { Ok(1) }`, `fn(x : Int) -> (Option[String], Option[Int]) { (None, Some(x)) }`, or annotate the receiving parameter or binding.
- Tuple, container, or `Result` wrapper: `let p : (Option[Int], Int) = (None, 1)`, `let xs : Array[Option[Int]] = [None]`, `let r : Result[Option[Int], String] = Ok(None)`.
- Discarded `?` statement: bind or annotate the inner `Option` before applying `?` (for example `let inner : Option[Int] = None; Some(inner)?;`); bare `None?` in an `Option`-returning function still refines to `Option[Unit]`, and `Ok(x)?` / `Err(e)?` in a `Result`-returning function refine the missing half from the enclosing return type (or `Unit` for `Err(e)?`).

When a name is bound to an open `Result` half that is later used at a conflicting type or in an operation that depends on its type (`e.length()`, `e.code`, `e(1)`, `e == e`, `"\{e}"`, `e as Int`, a tuple or variant pattern, a loop over it, a type parameter bounded by a trait), write the type where the value is made. If `e(1)` means a function called `e`, rename the local.

```pion before
fn size(n : Int) -> Int {
  match (if n > 0 { Ok(n) } else { Ok(0) }) {
    Ok(v) => v
    Err(e) => e.length()
  }
}
```

```pion after
fn size(n : Int) -> Int {
  let r : Result[Int, String] = if n > 0 { Ok(n) } else { Ok(0) }
  match r {
    Ok(v) => v
    Err(e) => e.length()
  }
}
```

A generic function used as a value (`let f = first`) is reported where nothing shows what its type parameters stand for. Write its type: after the name of the `let`, or in an expression as `first as (Array[Int]) -> Int`. A place with a known type needs none (`apply(first, xs)`). Type parameters of the function around do not count, even if they have the same names. A closure that calls it works as well: `fn(xs : Array[Int]) { first(xs) }`.

No type written at the use, or around a call, can say what a type parameter is that the function's own type does not mention (`T` in `fn count[T : Shape]() -> Int`). One that nothing needs is accepted. One that has a bound is reported, and so is one whose values the body compares, uses as keys of a `Map` or computes with, itself or through a function it calls. Give the function a parameter or a result whose type mentions it.

```pion before
fn first[T](xs : Array[T]) -> T {
  xs[0]
}

pub fn main() -> Int {
  let f = first
  f([4, 2])
}
```

```pion after
fn first[T](xs : Array[T]) -> T {
  xs[0]
}

pub fn main() -> Int {
  let f : (Array[Int]) -> Int = first
  f([4, 2])
}
```

### E_MUT_ALIASING

A `mut` argument names the same place as another argument of the call, or a part of it. Pass distinct places, such as disjoint fields, or take a separate copy before the call where that keeps the intended behavior.

A `mut` argument is copied in and written back when the call returns, so two that overlap would each undo what the other wrote.
The check compares places (`x`, `x.f`, `a[i]`), not the objects behind them: two names of one array pass.
An argument of a plain value type (`Int`, `String`, a struct of such fields) that is not `mut` receives its value before the call and may overlap.
In `f(mut a[k], mut k)` the first place depends on the second: copy the index into a local first.

```pion before
pub fn swap(mut a : Int, mut b : Int) -> Unit {
  let t = a
  a = b
  b = t
}

pub fn bad() -> Int {
  let mut x = 1
  swap(mut x, mut x)
  x
}
```

```pion after
pub fn swap(mut a : Int, mut b : Int) -> Unit {
  let t = a
  a = b
  b = t
}

pub fn ok() -> Int {
  let mut x = 1
  let mut y = 2
  swap(mut x, mut y)
  x
}
```

### E_VERIFY_REMOVED

`#verify`, `#verify_opaque`, `#verify impl` and `#![verify]` were removed. `pionc extract-lean` translates every function, marked or not, so delete the attribute; the `"machine"` edit does that.
The attribute never took arguments, so for one followed by `(` there is no edit: read what the parentheses hold before you delete it.

The program behaves as before with one exception: in a `#verify` function a division by zero, `MIN / -1` and a shift count outside the width of the type panicked, and now they do what they do in any other function.
A function that relied on that panic checks its operands itself.
In `pion.toml` delete the `[verify]` section.

```pion before
#verify
pub fn add(x : Int, y : Int) -> Int {
  x + y
}
```

```pion after
pub fn add(x : Int, y : Int) -> Int {
  x + y
}
```

---

## Derive Diagnostics (`#derive(Json)`, `#derive(Show)`, `#derive(FromTree)`, `#json`)

### E_DERIVE_UNKNOWN

`#derive(...)` names an unsupported derive (not `Eq`, `Json`, `Show`, `FromTree`, `ToTree`) or targets a non-`struct`/`enum`.

A near miss carries a did-you-mean hint, and `#derive(Json)` / `#derive(Show)` / `#derive(ToTree)` only apply to `struct` or `enum` (`#derive(FromTree)` to `struct` or an adjacently tagged `enum`). Unknown derive names used to be ignored; they are errors now so a typo never compiles silently. `Clone`, `Copy` and `Debug`, and a name for a derive the list already has, are to be removed: the compiler ignored them before, so the program behaves as it did. Their fix-it says so and they carry no edit (in some layouts a removal glues the tokens around it, `true#derive(Clone)pub struct` becoming `truepub struct`). `Debug` is written out of habit and nothing reads it; to format the type, write `Show` (and import `fmt`). A name that most likely means one derive (a near miss such as `Jsn`, or `PartialEq` / `Display` / `Serialize`) carries a `"maybe"` edit writing it: the guess can be wrong (`Neq`, `Lt`), and the derive can fail to compile where the name was ignored (`#derive(Eq)` on a type with a field without `Eq`, or with a hand-written `impl Eq`). Other names (`Hash` below) carry none, and that edit is given only for an attribute written on one line with nothing but names, commas and blanks between its parentheses (none for one across lines, with a comment, or unclosed).

```pion before
#derive(Eq, Hash)
pub struct Point {
  x : Int
}
```

```pion after
#derive(Eq)
pub struct Point {
  x : Int
}
```

### E_DERIVE_NO_PROVIDER

`#derive(Json | FromTree | ToTree | Show)` needs an import of the package with its traits (`json`, `fmt`) in the same file.

`#derive(Json)` needs an import of a package exporting `pub trait WriteJson` and `pub trait FromJson` (the standard library's `json`), `#derive(FromTree)` one exporting `pub trait TreeNode` (`json` too), and `#derive(Show)` one exporting `pub trait Show` (`fmt`), in the same file. Add `json = { std = true }` / `fmt = { std = true }` under `[dependencies]` in `pion.toml` and the `import`. The diagnostic's edit inserts the `import` on a line of its own after the file's last `import`, or with none after its shebang and file-level `#![...]` attributes, unless something else follows them on their line (`"machine"` when a dependency already in `pion.toml` provides the traits, `"maybe"` when the `pion.toml` line is still to add).

```pion before
#derive(Show)
pub struct Empty {}
```

```pion after
// @pkg fmt
pub trait Show {
  show(self : Self, sb : StringBuilder) -> Unit
}
// @pkg app
import "fmt"

#derive(Show)
pub struct Empty {}
```

### E_DERIVE_AMBIGUOUS_PROVIDER

Two imports of the file both provide the traits a derive needs (for example `fmt` and a registry package with the same `Show`). Remove one of the imports from this file.

```pion before
// @pkg fmt
pub trait Show {
  show(self : Self, sb : StringBuilder) -> Unit
}
// @pkg fmt2
pub trait Show {
  show(self : Self, sb : StringBuilder) -> Unit
}
// @pkg app
import "fmt"
import "fmt2"

#derive(Show)
pub struct Empty {}
```

```pion after
// @pkg fmt
pub trait Show {
  show(self : Self, sb : StringBuilder) -> Unit
}
// @pkg app
import "fmt"

#derive(Show)
pub struct Empty {}
```

### E_DERIVE_ATTR

A `#json(...)` on a type, struct field or enum variant is invalid or does not fit the type's derives.

On a struct field or enum variant this covers an unknown key (`rename`, `default`, `skip` and `omit_default` are the only ones; a variant takes only `rename`), a repeated key, a missing `= value`, `skip` without a `default` on a non-`Option` field, two members serialized under the same JSON key, any other attribute on a member, or `#json` on a type without `#derive(Json)` or `#derive(FromTree)`.
Two members whose keys meet after the type's `rename_all` are the same error, and so is the container attribute above the type, `#json(rename_all = "...", tag = "...", content = "...", omit_default)`: an unknown key or `rename_all` case (did-you-mean among serde's eight), a repeated key or a second `#json(...)`, an empty or non-literal value, `tag` / `content` on a struct, `omit_default` on an enum, `content` without `tag`, `tag` equal to `content`, `#json(...)` above a function, `let`, `trait`, `impl` or method, and an internally tagged enum (`tag` without `content`) with a variant of two or more payloads (give it one struct payload, or add `content`).
`omit_default` needs a value a missing key decodes to: on a field that is neither `Option[_]` nor has a `default`, add `default = <expr>`; next to `skip`, remove it (the field is never written).
It is also this error on a field whose type has an `Option[Option[_]]` in it and whose `default` is compared as JSON: `None` and `Some(None)` are both `null` there, so a key left out could read back as another value (use one `Option[_]`, or remove `omit_default`; if it is on the struct, write it on the other fields instead).
With `#derive(FromTree)` it also covers `omit_default` on a struct without `#derive(Json)` (that derive only reads: remove it) and `#json(entry)`, which makes a list of the struct an object of rows: it takes a struct of exactly two fields, a `String` key with no `#json(...)` and a value whose only key is `default` (none on an `Option[_]`), and not together with `rename_all`, which has no field name to change there, or with `#derive(Json)`, which writes such a list as an array.
A key longer than 16383 bytes is this error too: use a shorter one.

```pion before
// @pkg fmt
pub trait Show {
  show(self : Self, sb : StringBuilder) -> Unit
}
impl Show for Int {
  fn show(self : Int, sb : StringBuilder) -> Unit {
    sb.write_string(self.to_string())
  }
}
// @pkg app
import "fmt"

#derive(Show)
pub struct Point {
  #json(rename = "px")
  x : Int
}
```

```pion after
// @pkg fmt
pub trait Show {
  show(self : Self, sb : StringBuilder) -> Unit
}
impl Show for Int {
  fn show(self : Int, sb : StringBuilder) -> Unit {
    sb.write_string(self.to_string())
  }
}
// @pkg app
import "fmt"

#derive(Show)
pub struct Point {
  x : Int
}
```

### E_DERIVE_UNSUPPORTED

`#derive(Json | FromTree | ToTree)` cannot represent a field or payload type (`Float`, `Bytes`, a `Map` with non-`String` keys, ...).

Unsupported types include `Float` (store a `Double`), `Bytes` and its views (store an `Array[Int]` or a base64 `String`), `FixedArray` (use `Array[T]` or `ImmArray[T]`), a `Map` with non-`String` keys (JSON keys are strings), a function or a `dyn` value.
Under `#json(tag = "...")` without `content` (internally tagged), the single payload of a variant must encode as a JSON object the tag goes into: a primitive, `String`, `Option[_]`, an array or a tuple is rejected (wrap it in a `#derive(Json)` struct or a `Map[String, V]`, or add `content = "..."` for adjacent tagging).
`#derive(FromTree)` takes non-generic structs only (an enum: read a `String` and turn it into the enum where it is used). Its values share what did not change with the next ones, so it takes no `mut` field and no `Array`, `FixedArray` or `Map` (use `ImmArray[_]`, for a `Map` a list of `#json(entry)` structs), and as numbers only `Int`, `Int64` and `Double`; the message says what to write for each other type.

```pion before
// @pkg json
pub struct DecodeError {
  reason : String
}
pub struct Reader {
  text : String
}
pub fn Reader::begin_object(self : Reader) -> Result[Unit, DecodeError] {
  Ok(())
}
pub fn Reader::next_key(self : Reader) -> Result[Bool, DecodeError] {
  Ok(false)
}
pub fn Reader::skip_value(self : Reader) -> Result[Unit, DecodeError] {
  Ok(())
}
pub trait WriteJson {
  write_json(self : Self, sb : StringBuilder) -> Unit
}
pub trait FromJson {
  fn read_json(r : Reader) -> Result[Self, DecodeError]
}
// @pkg app
import "json"

#derive(Json)
pub struct Sample {
  level : Float
}
```

```pion after
// @pkg json
pub struct DecodeError {
  reason : String
}
pub struct Reader {
  text : String
}
pub fn Reader::begin_object(self : Reader) -> Result[Unit, DecodeError] {
  Ok(())
}
pub fn Reader::next_key(self : Reader) -> Result[Bool, DecodeError] {
  Ok(false)
}
pub fn Reader::skip_value(self : Reader) -> Result[Unit, DecodeError] {
  Ok(())
}
pub trait WriteJson {
  write_json(self : Self, sb : StringBuilder) -> Unit
}
pub trait FromJson {
  fn read_json(r : Reader) -> Result[Self, DecodeError]
}
// @pkg app
import "json"

#derive(Json)
pub struct Sample {}
```

## Cross-Language Agent Habit Diagnostics

### E_HABIT_ANGLE_GENERICS

Pion uses square brackets `[T]` (not angle brackets `<T>`) for generic type parameters and generic type arguments. Replace `<...>` with `[...]`.

```pion before
struct Pair<T> {
  first : T
  second : Option<T>
}

pub fn id<T>(x : T) -> T {
  x
}
```

```pion after
struct Pair[T] {
  first : T
  second : Option[T]
}

pub fn id[T](x : T) -> T {
  x
}
```

### E_HABIT_RUST_REF

Pion has no Rust-style `&T` / `&mut T` reference types or `&x` / `&mut x` borrow expressions. Pass values directly, or use `mut x` for in-out parameters and arguments.

```pion before
fn inc(mut x : Int) -> Unit {
  x = x + 1
}

pub fn main() -> Int {
  let mut n = 1
  inc(&mut n)
  n
}
```

```pion after
fn inc(mut x : Int) -> Unit {
  x = x + 1
}

pub fn main() -> Int {
  let mut n = 1
  inc(mut n)
  n
}
```

### E_HABIT_RUST_ATTR

Unsupported Rust-style `#[...]` attribute; use Pion's `#...` / `#![...]` attributes or `test "name" { ... }`.

Pion only supports `#derive(Eq)`, `#no_io`, `#render_thread`, `#any_thread`, `#into`, `#try`, `#wasm_import(...)`, and `#thread_local` (plus the file-level `#![no_io]`, `#![render_thread]` and `#![renamed("old", "new")]`, and `test "name" { ... }` for tests). Unsupported Rust-style `#[...]` attributes are rejected with a clear hint; an unknown attribute without brackets (`#foo`, `#foo(...)`, `#!foo`) is `E_PARSE`, so no attribute is ever silently ignored.

```pion before
#[inline]
pub fn add(a : Int, b : Int) -> Int {
  a + b
}
```

```pion after
pub fn add(a : Int, b : Int) -> Int {
  a + b
}
```

### E_HABIT_JS_CONST

Pion uses `let` (not `const`) for both immutable local bindings and top-level constants. Replace `const` with `let`.

```pion before
const BASE : Int = 10

pub fn main() -> Int {
  const x = BASE + 1
  x
}
```

```pion after
let BASE : Int = 10

pub fn main() -> Int {
  let x = BASE + 1
  x
}
```

### E_HABIT_JS_FUNCTION

Pion uses `fn` (not `function`) to declare functions and closures. Replace `function` with `fn`.

```pion before
pub function add(a : Int, b : Int) -> Int {
  a + b
}
```

```pion after
pub fn add(a : Int, b : Int) -> Int {
  a + b
}
```

### E_HABIT_STRICT_EQ

Pion uses `==` and `!=` (not JavaScript `===` and `!==`) for value equality and inequality. Replace `===` with `==` and `!==` with `!=`.

```pion before
pub fn same(a : Int, b : Int) -> Bool {
  a === b && a !== 0
}
```

```pion after
pub fn same(a : Int, b : Int) -> Bool {
  a == b && a != 0
}
```

### E_HABIT_ARROW_FN

Pion uses `fn(...) { ... }` (not JavaScript `(...) => { ... }`) for closures. Replace arrow functions with `fn(...) { ... }`.

```pion before
pub fn apply(x : Int) -> Int {
  let f = (v : Int) => { v + 1 }
  f(x)
}
```

```pion after
pub fn apply(x : Int) -> Int {
  let f = fn(v : Int) { v + 1 }
  f(x)
}
```

### E_HABIT_MOONBIT_PKG

Pion uses `pkg::name` (not MoonBit `@pkg.name`) for cross-package symbol references. Replace `@pkg.name` with `pkg::name`.

```pion before
// @pkg dep
pub fn add(a : Int, b : Int) -> Int {
  a + b
}

// @pkg app
import "dep"

pub fn main() -> Int {
  @dep.add(1, 2)
}
```

```pion after
// @pkg dep
pub fn add(a : Int, b : Int) -> Int {
  a + b
}

// @pkg app
import "dep"

pub fn main() -> Int {
  dep::add(1, 2)
}
```

### E_GUARD_ELSE_NOT_DIVERGE

The `else` block of `guard cond else { ... }` must diverge on every reachable path.

Diverging forms are `return`, enclosing-loop `break`/`continue`, `panic`/`abort`, or an infinite `while true` without a reachable `break`.

```pion before
pub fn unwrap_pos(x : Int) -> Int {
  guard x > 0 else {
    let _ = 0
  }
  x
}
```

```pion after
pub fn unwrap_pos(x : Int) -> Int {
  guard x > 0 else {
    return 0
  }
  x
}
```

### E_CONST_CYCLE

Top-level `let` bindings in a package cannot form a cyclic initialization dependency (directly or through the functions of the package that they call).
What an expression calls without naming it counts too: the `equal` that `==`, `!=`, `contains`, `index_of` or a constant in a pattern runs, and the `#into` function that converts an argument or the error of `?`.

A trait method called on a type parameter, `x.m()` or `T::m()`, counts as every method `m` of the package, and `a == b` of a type parameter as every `equal`. If only the `m` of another type reads the `let`, call `m` on the type itself, or compute the value in a function that runs later.

A function that is only stored or handed on inside the package does not count until something calls it. The compiler does not work out conditions, nor which element of a container it is unless a number tells (`[one, read_a][0]()`): `let A : Int = [one, read_a][n]()` counts as a call of `read_a`. Call the function that you mean by its name, or compute the value in a function that runs later.
Where function values can go so many ways that following them takes too long, only calls by name and those found until then are reported.

A function that another package is given counts as called there, and so does one that this gives back to it, also where that package only keeps them for later (`let A : Int = bus::on_close(read_a)`). Hand them over in a function that `main` calls.

```pion before
let A : Int = get_b()
let B : Int = A + 1

fn get_b() -> Int {
  B
}

pub fn main() -> Int {
  A
}
```

```pion after
let B : Int = 41
let A : Int = get_b()

fn get_b() -> Int {
  B + 1
}

pub fn main() -> Int {
  A
}
```

### Delimiter missing, too many or another one (`E_PARSE`)

Each mistake is one report, next to it: the parser takes the indentation as what was meant, and reads the rest of the file as if the mistake were corrected.
Here the `}` of the `if` is missing:

```pion
fn a(x : Int) -> Int {
  if x > 1 {
    f(x)   // E_PARSE: expected `}` to close the `{` on line 2, found `x`
  x
}
```

The attached edit inserts what is missing, removes what is too many, or writes the delimiter that belongs there.
It is `"maybe"`, because the layout does not tell everything:

- `f(a, g(b)` lacks a `)` at its end or behind another argument.
- More than the delimiter may be missing, such as further arguments, elements or statements.
- In code that is not indented as `pionc fmt` does it, the place may be further off.

Close a block or declaration body with `}`, a call or tuple with `)`, and an array or type argument list with `]`, also after a trailing semicolon or comma.
Until the report is gone, the types in the top-level declaration that has it are not checked; those of all others are.

### Mistake in what other declarations see (`E_PARSE`)

A name, a parameter, a type, a field, a variant, the head of a method, an attribute or an `import` that cannot be read is missing wherever it is used.
So the type checker reports nothing in the package until that is mended: correct the `E_PARSE` first and check again, there may be more to report then.

```pion
struct Point {
  x Int        // E_PARSE: expected `:` and field type for `x`
  y : Int
}

fn norm(p : Point) -> Int {
  p.x + p.z    // no diagnostic yet
}
```

A mistake in a body, in the value of a constant or in a `test` takes nothing from the others: they are checked as usual, and so they are where a missing or misplaced delimiter was put right.

### Missing `,`, `:` or `in` (`E_PARSE`)

`f(1 2)`, `[1 2]` and `(1 "one")` need a `,` between the two, and so do parameters and arguments on lines of their own.
`fn f(x Int)` and `P::{ x 1 }` need a `:`.
The attached edit inserts it. It is `"maybe"`, because an operator could be missing instead.
`for x of xs { ... }` and `for x xs { ... }` are written `for x in xs { ... }`.

### JSX element without its closing tag (`E_PARSE`)

`<Tag ...>` needs a `</Tag>` behind its children. Without children, write `<Tag ... />`.
The report names the line of the element, and stands at the first child that is indented no deeper than it: before that one the closing tag belongs.
The attached edit writes it there, or the `/`. It is `"maybe"`, because one of the children may belong outside.

### Unknown escape in a string (`E_PARSE`)

A backslash before an ASCII character that no escape has used to be dropped: `"\d+"` was `d+`, and `"Hello \(name)"` printed `Hello (name)`.

- For a value in the text, write `\{name}`. The attached edit does this for a plain name. It is `"maybe"` because the text could be meant as it stands.
- For a backslash in the text, write `\\`: `"\\d+"`.
- For the text as it was, leave the backslash out: `"d+"`, `"Hello (name)"`.

### Invalid byte, char, and hex literals (`E_PARSE`)

Byte literals (`b'...'`), char literals (`'...'`), and hex integer literals (`0x...`) are validated strictly by the lexer (`SPEC.md` §3.1).
Where a single rewrite preserves the previous value, the diagnostic attaches a `"machine"` edit:

- **Unknown escape in a char literal** (`'\q'`, `'\中'`): write the character without the backslash (`'q'`, `'中'`), or use a valid escape (`\n`, `\r`, `\t`, `\\`, `\'`, `\"`, `\0`, `\xHH`, `\u{H...}`). Single-character literals carry a `"machine"` edit removing the `\`.
- **Unknown escape in a byte literal** (`b'\d'`, `b'\é'`): for a single ASCII character, remove the backslash (`b'd'`); for a single Latin-1 scalar `0x80..=0xFF`, write `\xHH` (`b'\xE9'`). Both carry a `"machine"` edit. Non-ASCII scalars above `0xFF` (such as `b'\中'`) carry no automatic edit — use a char literal `'...'` or an explicit byte sequence.
- **Unicode escape in a byte literal** (`b'\u{...}'`): byte literals hold one 8-bit byte (`0x00..=0xFF`). When the escape is a valid scalar in `0x00..=0xFF` (such as `b'\u{41}'`), a `"machine"` edit rewrites it to `\xHH` (`b'\x41'`). Values above `0xFF` (such as `b'\u{1234}'` or `b'\u{10FFFF}'`) and malformed escapes carry no automatic edit — use `\xHH` for a byte or `'...'` for a `Char`.
- **Non-ASCII character in a byte literal** (`b'é'`, `b'中'`): a single Latin-1 scalar `0x80..=0xFF` (`b'é'`) carries a `"machine"` edit rewriting it to `\xHH` (`b'\xE9'`). Scalars above `0xFF` (`b'中'`, `b'😀'`) carry no automatic edit — use `'...'` for a `Char` or UTF-8 string/bytes literals.
- **Empty or multi-item byte/char literals** (`b''`, `b'abc'`, `''`, `'abc'`): no automatic edit; write a single byte/character, or use `"..."` / `Bytes` for multiple items.
- **Truncated or invalid `\x` escapes** (`b'\x1'`, `b'\xGG'`, `'\x1'`, `'\xGG'`): no automatic edit; write two hexadecimal digits after `\x` (e.g. `\x01`, `\x41`).
- **Empty hex integer literals** (`0x`, `0X`, `0x_`, `0xL`, `0xU`, `0xUL`): no automatic edit; write at least one hexadecimal digit after `0x` (e.g. `0x0`, `0x0L`, `0x0U`, `0x0UL`).

### Reserved keyword used as a name (`E_PARSE`)

`scope`, `type`, `match`, `guard`, `val` and the other keywords of `SPEC.md` §3.1 cannot name a parameter, a local, a loop variable or a field.
The diagnostic points at the declaration and says to choose another name; rename the uses with it.
Uses of a parameter, a `let` or tuple binding, a loop variable or a closure parameter are not reported again:

```pion
fn width(scope : Rect) -> Int { // E_PARSE: expected parameter name, found `scope`
  scope.right - scope.left      // no further diagnostic
}
```

Every declaration that reuses the name is reported, and so are other syntax errors in the same function.
A use that could also be the keyword's own syntax is read as that syntax and may report again, for example a call `scope(x)` or `match - 1`.
There is no automatic edit because the new name is a choice.

### Variable named `unsafe` before a body (`E_PARSE`)

`unsafe {` on one line always starts an unsafe block, also in an `if`, `while`, `match` or `for` head.
After `if unsafe { a } else { b }` the head has no body left, and the diagnostic points at `unsafe`.

- For a variable of that name, write `if (unsafe) { a } else { b }`. The attached edit does this. It is `"maybe"` because the body could be missing instead.
- For an unsafe block as the condition, add the body: `if unsafe { ready(p) } { a } else { b }`.

### Array type written `T[]` (`E_PARSE`)

`Int[]` used to be read as `Int`, so `fn first(xs : Int[]) -> Int { xs }` compiled and took one number.
Write `Array[Int]`, as the attached edit does, or `Int` where one value was meant.
The edit is `"maybe"` because it changes the type of what compiled before.

### E_PARSE: nesting budget

The parser would recurse deeper than 256 units in one file (`SPEC.md` §3.3).
Call arguments, collection and struct literal elements, prefix operators (`-`, `!`, `move`, `&`), blocks, JSX elements, type arguments and sub-patterns each open one unit while they are being parsed.
The parser reads chains in a loop, so the length of `a + b + ...`, `1 + (1 + (...))`, `a |> f |> ...`, `a.f().g()...` or `if .. else if ..` needs no extra budget.
The diagnostic points at the token that would open unit 257 and carries no edit, since where to cut is a choice.
Parsing of that file stops there, and the file publishes no declaration and reports nothing after this diagnostic.
So the type checker reports nothing in the package until this is fixed.

Fix it by naming the inner part, case by case:

- A deeply nested call or literal (`f(g(h(...)))`, `[[[...]]]`): bind the innermost levels to `let` locals and pass the locals.
- Deeply nested blocks or closures: move the inner part into a helper function.
- A deeply nested type or pattern: name the inner type with a `struct` or `enum`, or match in two steps.
- Generated code: have the generator emit `let` temporaries every few levels.

---

## Code generation limits

### E_MONO_LIMIT

Specialization exceeded a code generation limit.

The diagnostic points to the function declaration for the first request over the limit.
It reports requests and type argument nodes charged so far, then lists up to ten generic symbols by number of queued specializations.
Start with the most frequent symbols when looking for work to move into a shared helper.
The rejected request is excluded from both counts.
A package or file can type-check successfully and reach the limit when building, running tests or compiling benchmarks.

- If a single request exceeds 1,024 type argument nodes or 64 levels after substitution, simplify its arguments.
  For example, give a nested tuple a concrete struct type so the generic function takes that type as one argument.
- If a generator exceeds 4,096 distinct requests or 65,536 nodes in total, reuse the same concrete types across calls or move common work into a non-generic helper.
  In a package that uses `Strong` / `Weak` or imports one that does, every generic function called or taken as a value with known type arguments is a request (`SPEC.md` §3.3).
  Optional checks of concrete instances against a shared implementation count toward the same limits.

There is no automatic edit because these changes depend on the intended types and interfaces.

## Built-in Linter Diagnostics (`pionc lint`)

The 43 mandatory `L_*` codes below are checked by `pionc lint` (and verified by `compiler/src/core/diagnostics_doc_test.pion`).

### L_IMPLICIT_IMPORT

A file references an external package alias (`dep::...`) without declaring `import "dep"` in that file, relying on an `import` written in another file of the same package.

```pion before
// @pkg dep
pub fn add(a : Int, b : Int) -> Int {
  a + b
}

// @pkg app
// @file a.pion
import "dep"

pub fn fa() -> Int {
  dep::add(1, 2)
}

// @file b.pion
pub fn fb() -> Int {
  dep::add(3, 4)
}
```

```pion after
// @pkg dep
pub fn add(a : Int, b : Int) -> Int {
  a + b
}

// @pkg app
// @file a.pion
import "dep"

pub fn fa() -> Int {
  dep::add(1, 2)
}

// @file b.pion
import "dep"

pub fn fb() -> Int {
  dep::add(3, 4)
}
```

### L_UNUSED_IMPORT

A file declares an `import` whose alias is never referenced in that file (or duplicates an existing `import` in the same file). An import is also used when it settles which trait a method call in the file means (`SPEC.md` §3.2, **Which trait a call means**).

```pion before
// @pkg dep
pub fn add(a : Int, b : Int) -> Int {
  a + b
}

// @pkg app
import "dep"

pub fn main() -> Int {
  42
}
```

```pion after
// @pkg dep
pub fn add(a : Int, b : Int) -> Int {
  a + b
}

// @pkg app
pub fn main() -> Int {
  42
}
```

### L_UNUSED_LOCAL

A local binding (`let`, tuple destructuring, loop variable, or `match`/`is` pattern binding) is never referenced in its scope. Prefix intentionally unused bindings with `_`.

```pion before
pub fn compute(x : Int) -> Int {
  let unused = x + 1
  x * 2
}
```

```pion after
pub fn compute(x : Int) -> Int {
  let _unused = x + 1
  x * 2
}
```

### L_WRAP_UNSAFE

With `pionc lint --fix --wrap-unsafe`, the machine edit wraps an unguarded call or expression in a lexical unsafe block.
That command applies only these edits, wraps what it can when other errors remain, and lists those errors in `diagnostics` with exit code `1`.
Left to fix by hand: `Ptr` parameters of safe functions, functions used as values and `#![forbid_unsafe]` files.

### L_UNUSED_UNSAFE

The block contains no operation that needs its unsafe context.
The machine edit removes the `unsafe` prefix.

```pion before
pub fn add_one(x : Int) -> Int {
  unsafe { x + 1 }
}
```

```pion after
pub fn add_one(x : Int) -> Int {
  { x + 1 }
}
```

### L_UNUSED_MUT

A local `let mut` binding is never reassigned, passed as `mut <place>`, or used as the receiver of a `mut self` method.

```pion before
pub fn double(x : Int) -> Int {
  let mut y = x * 2
  y
}
```

```pion after
pub fn double(x : Int) -> Int {
  let y = x * 2
  y
}
```

### L_UNREACHABLE_CODE

A statement appears after a statically diverging statement (`return`, `break`, `continue`, `panic`, or diverging block).

Any `Never`-returning call such as `panic`/`abort`, or an all-diverging `if`/`match`/block, also makes subsequent statements unreachable.
So does a pattern that matches every value: a small-letter name in a pattern is new, whatever else has that name, so in `match tab { home => ... search => ... }` only the first arm runs, and in `if let x = user { ... } else { ... }` the `else` never does. Write `_ if tab == home => ...` and `if let Some(x) = user`.

```pion before
pub fn f(x : Int) -> Int {
  return x + 1
  0
}
```

```pion after
pub fn f(x : Int) -> Int {
  return x + 1
}
```

### L_SELF_ASSIGN

A plain assignment `lhs = rhs` assigns a pure variable or field chain to itself (`x = x`, `self.pos = self.pos`).

```pion before
pub fn keep(n : Int) -> Int {
  let mut x = n
  x = x
  x
}
```

```pion after
pub fn keep(n : Int) -> Int {
  let x = n
  x
}
```

### L_FILE_TOO_LONG

A single `.pion` source file exceeds `10000` physical lines. Split it into multiple `.pion` files in the same package (same-package files share all symbols automatically).

```pion before
// @pad_lines 10000
pub fn ok() -> Int {
  1
}
```

```pion after
pub fn ok() -> Int {
  1
}
```

### L_RC_CLOSURE_CYCLE

A closure capturing a lexical binding is stored back into that same binding, container, or cell, forming an RC cycle.

This covers direct capture or transitive capture through another local closure, stored into the same binding, built-in container (`Array::push`/`extend`, `FixedArray::fill`, `Map::set`, `Mutex::set`, `cell[i] = ...`), or single-cell / `Ref[T]` box (`cell.v = ...`). Because Pion uses acyclic reference counting with no cycle collector, the cycle keeps the closure and everything it captures alive until explicitly cleared (this check is conservative and flow-insensitive, so later-drained queues and self-clearing one-shot closures are also flagged — prefer a named helper, pass state explicitly, or own the state in a `Strong[T]` and capture its `Weak[T]`).

```pion before
pub fn run_steps() -> Int {
  let step : Array[(Int) -> Int] = []
  step.push(fn(n : Int) -> Int {
    if n <= 0 {
      0
    } else {
      (step[0])(n - 1) + 1
    }
  })
  (step[0])(3)
}
```

```pion after
fn run_step(n : Int) -> Int {
  if n <= 0 {
    0
  } else {
    run_step(n - 1) + 1
  }
}

pub fn run_steps() -> Int {
  run_step(3)
}
```

### L_REDUNDANT_DISCARD

A `let _ = <call>` or `<expr> |> ignore` explicitly discards a non-must-check value that a bare statement already drops.

Only must-check values must be discarded explicitly (`Result` and `#try` enums, required by `E_UNHANDLED_RESULT`, and `Channel::send` / `Channel::send_via`, required by `L_IGNORED_MUST_CHECK`). `pionc lint --fix` deletes the `let _ = ` prefix or the ` |> ignore` suffix. `let _ = <ident>` / `<ident> |> ignore`, annotated `let _ : T = ...` (static type assertions), must-check values (`Result`, a `#try` enum, `Channel::send`, `Channel::send_via`), values whose type is unknown or diverging, dead values `L_UNUSED_RESULT` would report as bare statements (a pure call such as `let _ = xs.length()` keeps its discard), initializers that do not start with a plain name (literals, `(...)`, `if`, `match`, blocks), a locally bound `ignore` (including `if x is Some(ignore)`), and tail statements of blocks other than loop and `test` bodies (including `-> Unit` fn bodies, whose tail is checked against `Unit`) are never reported.

```pion before
fn tick(log : Array[Int], n : Int) -> Int {
  log.push(n)
  log.length()
}

pub fn run(log : Array[Int], n : Int) -> Int {
  let _ = tick(log, n)
  tick(log, n + 1) |> ignore
  n
}
```

```pion after
fn tick(log : Array[Int], n : Int) -> Int {
  log.push(n)
  log.length()
}

pub fn run(log : Array[Int], n : Int) -> Int {
  tick(log, n)
  tick(log, n + 1)
  n
}
```

### L_MUTEX_LOCK_UNBALANCED

A bare `m.lock()` is not matched by `m.unlock()` / `m.unlock(v)` on every path, is re-locked while held, or is unlocked without holding `m`.

Bare `m.lock()` is allowed on `Mutex[T]` when `T` is `Send` (non-`Send` payloads are rejected at typecheck with `E_NOT_SEND`). This lint triggers when a `return`, `?`, `.await`, `continue` or the end of the body is reached while the lock is held, when `m` is locked again while already held on that path (including through `m.with_lock(...)` / `m.update(...)` / `m.replace(...)` / `m.replace_with(...)` or inside their callback — `Mutex` is not reentrant, so this deadlocks), or when `m.unlock()` / `m.unlock(v)` is called without holding `m` via a bare `m.lock()` (including inside `m.with_lock(...)` / `m.update(...)` / `m.replace_with(...)`). Prefer `m.with_lock(fn(v) { ... })` or `m.update(fn(v) { ... })`, which release the lock on every path.

```pion before
pub fn peek_nonzero(m : Mutex[Int]) -> Int {
  let v = m.lock()
  if v == 0 {
    return 0
  }
  m.unlock()
  v
}
```

```pion after
pub fn peek_nonzero(m : Mutex[Int]) -> Int {
  m.with_lock(fn(v : Int) -> Int {
    if v == 0 {
      return 0
    }
    v
  })
}
```

### L_STRING_CONCAT_IN_LOOP

A `String` local declared outside a loop is grown with `s = s + e`, `s = e + s` or `s += e` inside it. Every such assignment allocates a new string and copies the whole accumulated text, so the loop costs O(N^2) in the final length. Build the text with one `StringBuilder` (`write_string`, then `to_string()` after the loop). Locals declared inside the loop body, an assignment followed in its block by an unconditional `return` (runs at most once) or `break` (then only an outer loop can repeat it), loops with a constant trip count (`for i in 0..<4`), loops whose condition reads `s.length()` / `s.is_empty()` (padding to a width: `while s.length() < w { s = "0" + s }`), statements after an unconditional top-level `s = <expr not reading s>` in the loop body (the string restarts every iteration), closures, and non-`String` `+` are never reported. Each (loop, variable) pair is reported once, at its first such assignment.

```pion before
pub fn join(xs : Array[String]) -> String {
  let mut s = ""
  for x in xs {
    s = s + x + ","
  }
  s
}
```

```pion after
pub fn join(xs : Array[String]) -> String {
  let sb = StringBuilder()
  for x in xs {
    sb.write_string(x)
    sb.write_string(",")
  }
  sb.to_string()
}
```

### L_RC_STRUCT_CYCLE

A write closes a cycle of strong references between heap objects named in one body, so reference counting never frees them (Pion has no cycle collector). The check never looks at type definitions alone (trees, lists and DOMs are fine); it follows only the strong edges the body itself creates: `let u = S::{ f: v }` (also `Some(v)`, `[v]`), `u.f = v`, `u.f = Some(v)`, `u.xs[i] = v`, `u.push(v)`, `u.set(k, v)`, `u.xs.push(v)`, `u.m.set(k, v)`, where `u` and `v` are locals or parameters of a non-`val` struct, `Array`, `FixedArray` or `Map` type. It reports the write that stores `v` into `u` when `v` already reaches `u` (or is `u`): `a.next = Some(a)`, `a.next = Some(b); b.prev = Some(a)`, `let c = Child::{ parent: p }; p.kids.push(c)`. Only edges that certainly still exist count: overwriting or clearing a field, container removals, any call that can run other code, rebinding a name, branches that disagree and loops drop them. Stores through a field of another object (`t.rt.ready.push(t)`, a run queue or registry) and `Weak[T]` / `Strong[T]` values are not tracked. Make the back edge a `Weak[T]` (`Strong::new(v)` owns the value, `s.downgrade()` goes in the back field). A cycle built across functions (`let xs = items_of(root); xs.push(root)`) is not reported: assert `os::check_live_growth(w, fn() { ... })` in a test, and put the values in a new array instead of pushing into one taken from `root`.

```pion before
struct Parent {
  name : String
  kids : Array[Child]
}

struct Child {
  parent : Parent
}

pub fn adopt(p : Parent) -> Int {
  let c = Child::{ parent: p }
  p.kids.push(c)
  p.kids.length()
}
```

```pion after
struct Parent {
  name : String
  kids : Array[Child]
}

struct Child {
  parent : Weak[Parent]
}

pub fn adopt(sp : Strong[Parent]) -> Int {
  let p = sp.get()
  let c = Child::{ parent: sp.downgrade() }
  p.kids.push(c)
  p.kids.length()
}
```

### L_IGNORED_MUST_CHECK

An expression statement drops a must-check value (`Channel::send`'s `Bool`, `Channel::send_via`'s `Int64`, or an uncovered `Result` or `#try` enum).

`Channel::send` returns `false` when the channel was closed and the value was never delivered, `Channel::send_via` returns the C callee's non-zero code when it did not take the value, and some `Result` positions are not covered by the checker's `E_UNHANDLED_RESULT`. Check it, or discard it explicitly with `let _ = ...` / `... |> ignore` when the outcome really does not matter. The same predicate exempts those explicit discards from `L_REDUNDANT_DISCARD`, so the two rules never disagree on one statement.

```pion before
pub fn produce(ch : Channel[Int], n : Int) -> Unit {
  for i in 0..<n {
    ch.send(i)
  }
  ch.close()
}
```

```pion after
pub fn produce(ch : Channel[Int], n : Int) -> Int {
  let mut sent = 0
  for i in 0..<n {
    if !ch.send(i) {
      break
    }
    sent = sent + 1
  }
  ch.close()
  sent
}
```

### L_DEBUG_ASSERT_SIDE_EFFECT

`--release` drops a write or IO inside `debug_assert`. Bind the result first.

Neither the condition nor the message runs in a release build.
Move changes to outer state and effectful `World` operations such as `fs_write` before the assertion.
Read-only queries such as `clock_now_ms`, `fs_exists` and `proc::pid_alive` are fine.
The lint follows function bodies, in this package and in path, git and workspace dependencies: `debug_assert(store.save(w, id).is_ok())` is reported when `save` ends in a file write two packages away. A `World` parameter alone does not trigger it.
For the standard library it trusts `mut` parameters and a fixed list of writes that take `World` first (`fs::write_all`, `fs::remove_file`, `fs::rename`, `fs::close`, `os::env_set`, `proc::start`, `term::make_raw`, ...).
A dependency's function that opens a file, reads it and closes it counts as a read; in the linted package's own code `fs::read` and `fs::close` always count.
A dependency's write to memory is reported only when the assertion calls the function directly, the write changes an argument, and nothing but success comes back (`Unit` or `Result[Unit, E]`), so a regex or a parser that fills its own cache stays quiet.
A trait method on a built-in type (`x.m()`, `Int::m(..)`) named like a built-in mutating method (`push`, `clear`, ...) counts as a write by that name alone, even if its `impl` only reads; what the body of the `impl` writes counts as well.
It can still miss effects behind `extern "C"` functions, `dyn` or type-parameter methods, callbacks, chains of more than 16 calls, a dependency's private globals, and a dependency's method that changes its receiver and returns a value (`store.next_id()`).

```pion before
pub fn consume(xs : Array[Int]) -> Unit {
  debug_assert(xs.pop().is_some())
}
```

```pion after
pub fn consume(xs : Array[Int]) -> Unit {
  let item = xs.pop()
  debug_assert(item.is_some())
}
```

### L_UNUSED_RESULT

An expression statement or dropped tail computes a pure value with no side effect, so the statement does nothing.

The value is not `Unit`, `Never` or must-check, and evaluating it is observationally pure (literals, locals, field reads, operators other than `/` and `%`, struct / array / variant literals, read-only built-in methods such as `length` or `copy`, and calls of functions that write nothing but objects they create themselves). The usual cause is a value-semantics builder whose result was meant to be kept: `cmd.with_about("x")` returns a new `Cmd` and leaves `cmd` unchanged. Assign the value, or discard it explicitly with `let _ = ...` when the statement is really meant to do nothing. A function that is named but not called (`on_press=fn() { save }`) does nothing either: call it, `save()`, or pass `save` itself. Setters that write their receiver, `xs.pop()`, calls with IO or that may panic, and indexing (a bounds check) are never reported. There is no automatic fix: inserting `let _ = ` would hide the bug.

```pion before
struct Cmd {
  name : String
  about : String
}

fn Cmd::with_about(self : Cmd, a : String) -> Cmd {
  Cmd::{ ..self, about: a }
}

pub fn describe(cmd : Cmd) -> String {
  cmd.with_about("Copies files")
  cmd.about
}
```

```pion after
struct Cmd {
  name : String
  about : String
}

fn Cmd::with_about(self : Cmd, a : String) -> Cmd {
  Cmd::{ ..self, about: a }
}

pub fn describe(cmd : Cmd) -> String {
  let described = cmd.with_about("Copies files")
  described.about
}
```

### L_MAP_KEYS_LENGTH

Query built-in `Map` directly instead of `.keys().{length,is_empty,contains}`. `--fix` drops `.keys()` on direct comment-free chains (for `contains(k)`, only when `k` is provably pure and local).

```pion before
pub fn count(m : Map[String, Int]) -> Int {
  m.keys().length()
}
```

```pion after
pub fn count(m : Map[String, Int]) -> Int {
  m.length()
}
```

### L_BUILTIN_METHOD_SHADOW

A `trait` implementation for a built-in type defines a method whose name collides with a built-in method on that type.

Applies to built-in types (`Int`, `Float`, `Double`, `String`, `Bytes`, etc.) and built-in method names such as `min`, `max`, `clamp`, `compare`, `abs`, `to_string`, or `length`. Because built-in methods always take precedence on direct calls (`x.compare(y)`) while generic `[T : Trait]` calls dispatch to the trait `impl`, the two call forms can silently diverge or fail with unexpected arity/type errors. Pure single-expression forwarding impls (`self.<m>(params...)` in parameter order, or `self` for `String::to_string`) are exempt. Rename non-forwarding trait methods to avoid colliding with the built-in method name. `Trait::m(x, ...)` calls the method of the impl even where `x.m(...)` calls the built-in one.

```pion before
trait CustomOrd {
  fn compare(self : Self, other : Self) -> Int
}

impl CustomOrd for Int {
  fn compare(self : Int, other : Int) -> Int {
    other - self
  }
}
```

```pion after
trait CustomOrd {
  fn custom_cmp(self : Self, other : Self) -> Int
}

impl CustomOrd for Int {
  fn custom_cmp(self : Int, other : Int) -> Int {
    other - self
  }
}
```

### L_REMOVE_FRONT_IN_LOOP

Calling `xs.remove(0)` (literal `0`) inside a non-fixed loop on an `Array[T]` declared outside that loop shifts every remaining element on each iteration, costing O(N^2) in total. Drain from the back with `xs.pop()`, iterate with an index cursor, or use a ring buffer. Constant trip-count loops, paths followed in the same block by an unconditional `return` or `break`, non-zero or dynamic indices, and arrays declared inside the loop body are never reported. Each `(loop, variable)` pair is reported once.

```pion before
pub fn drain_front(xs : Array[Int]) -> Int {
  let mut sum = 0
  while xs.length() > 0 {
    sum += xs.remove(0)
  }
  sum
}
```

```pion after
pub fn drain_front(xs : Array[Int]) -> Int {
  let mut sum = 0
  let mut i = 0
  while i < xs.length() {
    sum += xs[i]
    i += 1
  }
  sum
}
```

### L_LOOP_TRANSIENT_BUFFER

A `StringBuilder`, `Array`, or `Map` created empty inside a non-fixed loop body is written and read only inside that iteration without escaping the loop. Hoist the buffer above the loop and clear it at the start of each iteration (`sb.reset()` for `StringBuilder`, `xs.clear()` for `Array`, `m.clear()` for `Map`) to avoid reallocating on every iteration. `Bytes` has no `clear`/`reset` method and is never reported. Constant trip-count loops, escaping or captured buffers, `return`/`break` paths, and write-only or read-only buffers are never reported.

```pion before
pub fn format_all(xs : Array[String]) -> Int {
  let mut total = 0
  for x in xs {
    let sb = StringBuilder()
    sb.write_string(x)
    total += sb.length()
  }
  total
}
```

```pion after
pub fn format_all(xs : Array[String]) -> Int {
  let mut total = 0
  let sb = StringBuilder()
  for x in xs {
    sb.reset()
    sb.write_string(x)
    total += sb.length()
  }
  total
}
```

### L_SILENT_TRY_DISCARD

A `match` on a `Result` (or on a `#try` enum, `SPEC.md` §3.8) has two or more unguarded arms whose patterns discard the payload (`_`, `_*`, `Ok(_)`, `Err(_)`) and whose bodies are all empty (`()` or `{}`). This silently swallows errors while bypassing `L_IGNORED_MUST_CHECK`. Handle `Err(e)` explicitly, or write `let _ = <expr>` when discarding the result is intentional. Explicit `let _ = r` and `r |> ignore` remain accepted and are never reported by this rule.

```pion before
pub fn ignore_err(r : Result[Int, String]) -> Unit {
  match r {
    Ok(_) => ()
    Err(_) => ()
  }
}
```

```pion after
pub fn ignore_err(r : Result[Int, String]) -> Unit {
  let _ = r
}
```

### L_BOOL_COMPARISON

Redundant `Bool` comparison with `true`/`false`; use `x` or `!x`.

Both sides being boolean literals are left to `L_SELF_COMPARISON`.

```pion before
pub fn is_ready(ok : Bool) -> Bool {
  ok == true
}
```

```pion after
pub fn is_ready(ok : Bool) -> Bool {
  ok
}
```

### L_DOUBLE_NEGATION

Redundant `!!e` on a `Bool` expression; remove both `!`.

```pion before
pub fn keep(flag : Bool) -> Bool {
  !!flag
}
```

```pion after
pub fn keep(flag : Bool) -> Bool {
  flag
}
```

### L_REDUNDANT_IF_BOOL

`if c { true } else { false }` simplifies to `c` or `!c`.

```pion before
pub fn active(cond : Bool) -> Bool {
  if cond { false } else { true }
}
```

```pion after
pub fn active(cond : Bool) -> Bool {
  !cond
}
```

### L_EMPTY_ELSE

Empty `else {}` on a statement `if`; remove it.

```pion before
pub fn maybe_log(flag : Bool, w : World) -> Unit {
  if flag {
    io_println(w, "on")
  } else {}
}
```

```pion after
pub fn maybe_log(flag : Bool, w : World) -> Unit {
  if flag {
    io_println(w, "on")
  }
}
```

### L_IDENTICAL_BRANCHES

Identical `if`/`else` branches or duplicate pure `else if` guard.

```pion before
pub fn pick(flag : Bool, x : Int) -> Int {
  if flag { x + 1 } else { x + 1 }
}
```

```pion after
pub fn pick(flag : Bool, x : Int) -> Int {
  let _ = flag
  x + 1
}
```

### L_SELF_COMPARISON

Pure expression compared with itself; float `==`/`!=` and test comparisons exempt.

Comparisons (`==`, `!=`, `<`, `<=`, `>`, `>=`) are exempt inside `test`/`bench` blocks and `*_test.pion` files; `&&` and `||` remain reported.

```pion before
pub fn bad_eq(x : Int) -> Bool {
  x == x
}
```

```pion after
pub fn bad_eq(x : Int) -> Bool {
  x == 0
}
```

### L_MATCH_IS_PREDICATE

2-arm boolean `Option`/`Result` match; use `.is_some()`/`.is_ok()` etc.

```pion before
pub fn has_value(o : Option[Int]) -> Bool {
  match o {
    Some(_) => true
    None => false
  }
}
```

```pion after
pub fn has_value(o : Option[Int]) -> Bool {
  o.is_some()
}
```

### L_MANUAL_TRY

Manual `Ok`/`Err` or `Some`/`None` return match; use `e?`.

```pion before
pub fn inc(r : Result[Int, String]) -> Result[Int, String] {
  let x = match r {
    Ok(v) => v
    Err(e) => return Err(e)
  }
  Ok(x + 1)
}
```

```pion after
pub fn inc(r : Result[Int, String]) -> Result[Int, String] {
  let x = r?
  Ok(x + 1)
}
```

### L_MANUAL_UNWRAP_OR

2-arm `Option`/`Result` match with trivial fallback; use `.unwrap_or(d)`.

```pion before
pub fn or_zero(o : Option[Int]) -> Int {
  match o {
    Some(v) => v
    None => 0
  }
}
```

```pion after
pub fn or_zero(o : Option[Int]) -> Int {
  o.unwrap_or(0)
}
```

### L_REDUNDANT_TO_STRING

Redundant `.to_string()` on a `String`; remove it.

```pion before
pub fn same(s : String) -> String {
  s.to_string()
}
```

```pion after
pub fn same(s : String) -> String {
  s
}
```

### L_SB_TO_STRING_LENGTH

Use `sb.length()`/`sb.is_empty()` instead of `sb.to_string()...`.

```pion before
pub fn buf_empty(sb : StringBuilder) -> Bool {
  sb.to_string().is_empty()
}
```

```pion after
pub fn buf_empty(sb : StringBuilder) -> Bool {
  sb.is_empty()
}
```

### L_SB_WRITE_ALLOC

Avoid temp `String` in `sb.write_string(...)`.

Use `sb.write_substring(s, a, b)` for `s.slice(a, b)` (diag-only: `slice` panics OOB while `write_substring` clamps), `sb.write_builder(other)` for `other.to_string()`, and sequential `sb.write_string(...)` for `a + b`.

```pion before
pub fn push_pair(sb : StringBuilder, a : String, b : String) -> Unit {
  sb.write_string(a + b)
}
```

```pion after
pub fn push_pair(sb : StringBuilder, a : String, b : String) -> Unit {
  sb.write_string(a)
  sb.write_string(b)
}
```

### L_SLICE_EQ_ALLOC

Use `s.view(a, b).eq_str(t)` instead of `s.slice(a, b) == t`.

```pion before
pub fn has_prefix_at(s : String, t : String) -> Bool {
  s.slice(0, 2) == t
}
```

```pion after
pub fn has_prefix_at(s : String, t : String) -> Bool {
  s.view(0, 2).eq_str(t)
}
```

With the slice only on the right, the left operand runs first and may change what the slice reads, while `s.view(a, b).eq_str(t)` reads `s` before `t` runs. The swap is certain only for a `String` literal on the left, or a local or non-`#thread_local` constant there with a receiver and bounds that make no call and read no `#thread_local` binding. Otherwise the report has no edit, its `found` shows the operands in the order written, and the advice compares views in that order where the comparison stands: `t.as_view() == s.view(a, b)` (`t.as_view() != v` for `!=` on a `StrView`). That keeps the evaluation order, any `&&` or `||` short-circuit around the comparison, and the release point of every temporary: a `let` that binds the left operand first would release its temporaries (a `Strong` it reads through, for one) before the right operand runs. When both sides allocate, as in `u.to_string() == s.slice(0, 1)`, nothing is swapped: one edit compares the two views in the order written, `u == s.view(0, 1)`.

```pion before
pub fn first_is_z(ok : Bool) -> Bool {
  let mut s = "ab"
  let next = fn() -> String { s = "zz"; "z" }
  ok && next() == s.slice(0, 1)
}
```

```pion after
pub fn first_is_z(ok : Bool) -> Bool {
  let mut s = "ab"
  let next = fn() -> String { s = "zz"; "z" }
  ok && next().as_view() == s.view(0, 1)
}
```

### L_PUSH_LOOP_EXTEND

Use `dst.extend(src)` instead of `for x in src { dst.push(x) }`.

```pion before
pub fn append_all(dst : Array[Int], src : Array[Int]) -> Unit {
  for x in src {
    dst.push(x)
  }
}
```

```pion after
pub fn append_all(dst : Array[Int], src : Array[Int]) -> Unit {
  dst.extend(src)
}
```

The loop runs `src` before it reads `dst`, and `dst.extend(src)` reads `dst` first. When `src` makes a call or reads a `#thread_local` binding, the edit is made only for a `dst` that is an immutable local `src` does not mention. For any other `dst` (a field, a `let mut` binding), `src` may replace or change it first: the report has no edit, and the advice binds `src` to a fresh local in a block that takes the loop's place: `{ let src = ...; dst.extend(src) }`, with a name `dst` does not use. The block ends where the loop did, so the array is released at the same point: a `let` in the enclosing block would keep it, and any `Strong` in it, alive to that block's end. The loop is reported only when both arrays have the same element type: `push` may convert each element, as an `Int` into a `dyn Show`, while `extend` takes only an array of `dst`'s own element type. Nor is it reported for an element type that is `Send` but not pure immutable `Send` (a `Mutex[Int]`, a `Channel[Int]`, a `T : Send`): `push` keeps `dst` uniquely owned for such an element and `extend` does not, so after `dst.extend(src)` a later `move dst` would be `E_NOT_SEND`. Every element type that contains a type parameter and is not pure immutable `Send` counts as such an element, whatever its bounds, nested ones such as `Mutex[Array[T]]` included. A `src` that mentions the root of `dst` without sharing it gets the block advice and no edit, even when it is pure: a method call whose arguments mention its receiver's root (`[dst[0]]`, or any `if` or `match` outside a closure or block) leaves that root no longer uniquely owned, while the block keeps it. A `src` that shares the root of `dst` (`for x in dst { dst.push(x) }`, `for x in b.ys { b.xs.push(x) }`) is not reported at all.

```pion before
pub fn refill() -> Int {
  let mut dst : Array[Int] = [9]
  let reset = fn() -> Array[Int] { dst = []; [1] }
  for x in reset() {
    dst.push(x)
  }
  dst.length()
}
```

```pion after
pub fn refill() -> Int {
  let mut dst : Array[Int] = [9]
  let reset = fn() -> Array[Int] { dst = []; [1] }
  { let src = reset(); dst.extend(src) }
  dst.length()
}
```

### L_INDEX_OF_CONTAINS

Use `.contains(...)` / `.starts_with(...)` instead of `index_of` checks.

```pion before
pub fn has_comma(s : String) -> Bool {
  s.index_of(",") >= 0
}
```

```pion after
pub fn has_comma(s : String) -> Bool {
  s.contains(",")
}
```

### L_MAP_CONTAINS_THEN_GET

Use `m.get(k)` once instead of `m.contains(k)` then `m.get(k)`.

```pion before
pub fn fetch_or_zero(m : Map[String, Int], k : String) -> Int {
  if m.contains(k) {
    m.get(k).unwrap_or(0) + 1
  } else {
    0
  }
}
```

```pion after
pub fn fetch_or_zero(m : Map[String, Int], k : String) -> Int {
  match m.get(k) {
    Some(v) => v + 1
    None => 0
  }
}
```

### L_RAW_HEX_PUSH

Extract named constants or a byte table instead of 16+ `.push(0x..)` calls.

```pion before
pub fn emit(xs : Array[Int]) -> Unit {
  xs.push(0x01)
  xs.push(0x02)
  xs.push(0x03)
  xs.push(0x04)
  xs.push(0x05)
  xs.push(0x06)
  xs.push(0x07)
  xs.push(0x08)
  xs.push(0x09)
  xs.push(0x0a)
  xs.push(0x0b)
  xs.push(0x0c)
  xs.push(0x0d)
  xs.push(0x0e)
  xs.push(0x0f)
  xs.push(0x10)
}
```

```pion after
let HEADER : Array[Int] = [
  0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
  0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10,
]

pub fn emit(xs : Array[Int]) -> Unit {
  xs.extend(HEADER)
}
```

### L_MAP_GET_IS_SOME

Use `m.contains(k)` / `!m.contains(k)` instead of `m.get(k).is_some()` / `.is_none()`.

```pion before
pub fn has_key(m : Map[String, Int], k : String) -> Bool {
  m.get(k).is_some()
}
```

```pion after
pub fn has_key(m : Map[String, Int], k : String) -> Bool {
  m.contains(k)
}
```

### L_TO_BYTES_ALLOC

Skip `String`/`Bytes` copies in `.to_string().to_bytes()` or `.{to_bytes,to_string}().{length,is_empty}()`.

```pion before
pub fn buf_bytes(sb : StringBuilder, s : String) -> (Bytes, Int) {
  (sb.to_string().to_bytes(), s.to_bytes().length())
}
```

```pion after
pub fn buf_bytes(sb : StringBuilder, s : String) -> (Bytes, Int) {
  (sb.to_bytes(), s.length())
}
```

### L_IF_ELSE_LITERAL_CHAIN

Use `match` instead of 5+ `if/else if` literal equality branches on one value.

```pion before
pub fn code_name(c : Int) -> String {
  if c == 1 { "a" } else if c == 2 { "b" } else if c == 3 { "c" } else if c == 4 { "d" } else if c == 5 { "e" } else { "?" }
}
```

```pion after
pub fn code_name(c : Int) -> String {
  match c {
    1 => "a"
    2 => "b"
    3 => "c"
    4 => "d"
    5 => "e"
    _ => "?"
  }
}
```

### L_DUP_LITERAL_PREDICATE

Call the existing same-package string-set predicate instead of 6+ `||` literals.

```pion before
fn is_store(op : String) -> Bool {
  op == "storel" || op == "storew" || op == "storeh" || op == "storeb" || op == "stores" || op == "stored"
}
pub fn emit(op : String) -> Int {
  if op == "storel" || op == "storew" || op == "storeh" || op == "storeb" || op == "stores" || op == "stored" { 1 } else { 0 }
}
```

```pion after
fn is_store(op : String) -> Bool {
  op == "storel" || op == "storew" || op == "storeh" || op == "storeb" || op == "stores" || op == "stored"
}
pub fn emit(op : String) -> Int {
  if is_store(op) { 1 } else { 0 }
}
```

### L_MANUAL_SEARCH_LOOP

Use `arr.contains(target)` / `s.starts_with(p)` / `s.ends_with(p)` instead of a manual search loop.

```pion before
pub fn has_num(xs : Array[Int], x : Int) -> Bool {
  for y in xs {
    if y == x { return true }
  }
  false
}
```

```pion after
pub fn has_num(xs : Array[Int], x : Int) -> Bool {
  xs.contains(x)
}
```

### L_DEBUG_ASSERT_IN_TEST

Opt-in (`--rule L_DEBUG_ASSERT_IN_TEST`): `debug_assert` in tests is stripped in `--release`; use `assert` so checks always run.

This rule is disabled by default and runs only when explicitly passed via `pionc lint --rule L_DEBUG_ASSERT_IN_TEST`. Ordinary production functions outside `*_test.pion` and `bench` blocks are not reported. Nested `debug_assert` calls inside `cond` or `msg` are reported as well. Because switching from `debug_assert` to `assert` intentionally changes `--release` execution and switches message evaluation from eager to lazy, this rule is diagnostic-only and never emits `"machine"` edits; `pionc lint --fix --rule L_DEBUG_ASSERT_IN_TEST` leaves `debug_assert` sites untouched (while still applying `"machine"` edits from mandatory rules) so a person or agent can confirm `assert` is unshadowed and the behavior change is intended.

```pion before
test "checks sum" {
  debug_assert(1 + 2 == 3, "sum")
}
```

```pion after
test "checks sum" {
  assert(1 + 2 == 3, "sum")
}
```

---

## Parse Migration Notes

### Misplaced declaration attributes and `val` modifier (`E_PARSE` / `E_DERIVE_UNKNOWN`)

Declaration attributes and `val` fail closed instead of being silently dropped:
- `#no_io` / `#render_thread` applies only to `fn`, `impl` methods, bodied `extern "C" fn`, non-`#thread_local` top-level `let`, `test`, and `bench`. On `struct`, `enum`, `trait`, `impl`, `import`, bodyless `extern "C" fn`, or EOF it reports `E_PARSE` with a `"machine"` edit removing the attribute (mark individual `impl` methods or use `#![no_io]` instead). On top-level `let`, `#no_io` is now enforced (`E_NO_IO_VIOLATION` if the initializer or a nested closure uses `World` or IO).
- `#into` applies only to `fn` declarations (`impl` methods report `E_INVALID_INTO`). On `struct`, `enum`, `trait`, `impl`, `let`, `extern`, `test`, `bench`, `import`, or EOF it reports `E_PARSE` with a `"machine"` removal edit.
- Inside `impl` blocks, `#derive(...)` (`E_DERIVE_UNKNOWN`), `#try` (`E_PARSE`), and `#wasm_import(...)` (`E_PARSE`) on methods are rejected with `"machine"` removal edits.
- `val` applies only to `struct` declarations; before any other declaration or EOF it reports `E_PARSE` with a `"machine"` edit removing `val`.

### Invalid `extern "C"` link names (`E_PARSE`)

Every `extern "C" fn` declaration (imported or exported, explicit `= "..."` or defaulted to the Pion function name) emits its link name verbatim as an unquoted QBE link symbol and therefore must match `[A-Za-z._][A-Za-z0-9_.$]*`. Invalid explicit `= "..."` strings (such as empty strings, names starting with a digit or `$`, or names containing hyphens or spaces) are rejected at declaration time with `E_PARSE` and carry no automatic `"machine"` edit because link names must match the actual external ABI symbol.

Migration strategy by case:
- **Native C import/export**: set `= "..."` to match the actual imported/exported link symbol using `[A-Za-z._][A-Za-z0-9_.$]*` (note that `.` and `$` are QBE/assembler symbol characters rather than portable C identifier characters). If a foreign symbol cannot be represented as an unquoted QBE link symbol, expose a small C wrapper function with a valid C symbol name and bind to that wrapper.
- **Wasm32 `#wasm_import`**: keep a valid unquoted QBE link symbol (`[A-Za-z._][A-Za-z0-9_.$]*`) for `= "..."` (or omit `= "..."` to default to the Pion function name) and place arbitrary non-empty UTF-8 Wasm module/field names (such as hyphenated or digit-leading names) in `#wasm_import("mod", "name")`.

Before:
```pion
extern "C" fn host_size() -> Int = "host-size"
#wasm_import("host-mod", "log-i32")
extern "C" fn host_log(x : Int) -> Unit = "log-i32"
```

After:
```pion
// Match the actual C symbol (or a C wrapper with a valid C symbol name):
extern "C" fn host_size() -> Int = "host_size_wrap"
// Keep arbitrary Wasm names in #wasm_import("mod", "name"):
#wasm_import("host-mod", "log-i32")
extern "C" fn host_log(x : Int) -> Unit = "c_log_i32"
```

### Test function symbol colliding with `extern "C"` (`E_DUP_DEF`)

Each `test` block is emitted under the content-stable symbol `$pion_test_fn_h<16hex>` (first 16 lowercase hex digits of `SHA-256("pion_test_fn_v1\0" + name + "\0" + occ)`, with `_1`, `_2`, ... appended on hash collisions). When any emitted test symbol matches an `extern "C"` binding or export symbol from the same package or an imported package (or `--entry-symbol` / `--init-symbol`), test code generation fails with `E_DUP_DEF` instead of emitting duplicate QBE definitions.

This diagnostic carries no automatic `"machine"` edit because renaming either side changes external behavior: changing the `test "..."` display name changes `--filter` selectors and test output names, while changing the `extern "C"` link symbol changes the C ABI contract.

Migration strategy:
- **Fixed C ABI**: keep the `extern "C"` symbol unchanged, rename the colliding `test "..."` display name, and update any `--filter` selectors that reference it.
- **Both sides controlled**: rename the `extern "C"` symbol (and its corresponding C binding or export) together so it no longer matches the generated `pion_test_fn_h<16hex>` symbol.

Before:
```pion
extern "C" fn ext_clash() -> Int = "pion_test_fn_h6afccdc98adf1108"
test "x" { assert(true) }
```

After:
```pion
extern "C" fn ext_clash() -> Int = "pion_test_fn_h6afccdc98adf1108"
test "x_renamed" { assert(true) }
```

### E_DUP_DEF

A name or definition is declared more than once in the same scope or package (such as duplicate parameters, fields, variants, functions, constants, or user-trait `impl` blocks).

Within a package, each canonical `(Trait, T)` pair may have at most one `impl Trait for T` declaration (across files, import aliases, `pub use` re-exports, and `Float`/`Float32`). A second declaration is rejected with `E_DUP_DEF` naming where the first declaration appeared, and the first declaration stays active.

This diagnostic carries no automatic `"machine"` edit because removing either block could discard intended behavior. Remove the duplicate `impl`, or keep a single canonical implementation per `(Trait, T)` in the package.

```pion before
trait Tag {
  fn tag(self : Self) -> Int
}
struct P { v : Int }
impl Tag for P {
  fn tag(self : P) -> Int { 1 }
}
impl Tag for P {
  fn tag(self : P) -> Int { 2 }
}
```

```pion after
trait Tag {
  fn tag(self : Self) -> Int
}
struct P { v : Int }
impl Tag for P {
  fn tag(self : P) -> Int { 1 }
}
```
