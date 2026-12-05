<!--
Source of the built-in agent quick reference served by `pionc docs` (SPEC.md §5.11).

`scripts/gen-docs-index.py` compiles this file, together with facts it extracts
from the repository, into `compiler/src/cli/docs_index.pion`:
  - builtins: the method list of every built-in receiver type is read from
    `check_method_call` / `check_int_bitop_method` in compiler/src/core/types.pion;
  - errors: every `### E_*` / `L_*` section of docs/diagnostics.md contributes its
    first paragraph; every diagnostic code emitted by the compiler must be documented
    (there or here) and every documented code must still be emitted;
  - cli: the usage line of each command is read from `drv_usage_text()`;
  - world: the `World`-gated builtin list is read from `is_world_builtin`.
Every `§N.N` reference must name a SPEC.md heading and every `Type::method` must exist.
After editing, run `python3 scripts/gen-docs-index.py` (CI runs it with `--check`).

Format: `## <topic> — <title>` starts a topic; `### <key> | <aliases,...> | <§ref or -> | <title>`
starts an entry; the lines up to the next heading are its body.
-->

## syntax — Declarations and expressions

### fn | function,functions,params | §3.2 | Functions and parameters
Every `fn`/method declares parameter and return types (no cross-function inference).
  pub fn area(w~ : Int, h~ : Int = 1, scale? : Int) -> Int { w * h }
- `w~` labeled (`f(w=3)`, punned `f(w~)`), `p : T = d` default, `opt? : T` is `Option[T]` inside (`f(opt=v)`).
- Methods `fn Type::m(self : Type) -> R` called `v.m()`; statics `Type::new(...)`. `pub` exports (`alias::f`).
- 
### let | let_mut,mut,assignment,const | §3.3 | Bindings and assignment
`let x = 1`, `let mut n : Int = 0`, `n += 1` (all compound ops; `String +=`), `let (a, _, c) = t`, `t.0`. Writing an immutable binding is `E_TYPE_MISMATCH` (fix: `let mut`). Top-level `[pub] let NAME : T = e` constants; cycles `E_CONST_CYCLE`.

### literals | int,int64,string,char,byte,raw_string | §3.1 | Literals and strings
`42` Int (32-bit), `42L` Int64, `42U` UInt, `42UL` UInt64, `3.14` Double, `1.5f` Float, `b'a'` Byte, `'a'` Char. Strings are UTF-8 (`length()` = bytes), escapes `\n \t \\ \" \xHH \u{H}`, interpolation `"x=\{e}"`; raw multi-line strings are lines starting with `#|`.

### control_flow | if,while,for,loop,break,continue,guard | §3.3 | if / while / for / guard
`if c { a } else { b }` is an expression; `for i in 0..n` (`0..=n` closed), `for i, x in arr`, `while c { }`, `guard n > 0 else { return 0 }`.

### match | pattern,patterns,is,exhaustive | §3.3 | match, patterns, `is`
`match v { Some(s) if s.length() > 3 => 1, Some(_) => 2, None => 0 }`: nested tuple/variant/literal patterns with guards, exhaustive (`E_NON_EXHAUSTIVE`: add arms or `_ =>`). `if v is Some(x) { }` and `guard v is Pat else { }` test and bind.

### ? | try,question_mark,error_propagation | §3.3 | Postfix `?`
`r?` on `Result[T, E]` in a function returning `Result[_, E2]` (single-hop `#into` converts `E`), or on `Option[T]` in one returning `Option[_]`. A discarded `Result` is `E_UNHANDLED_RESULT` (`let _ = r`).

### closures | closure,lambda,fn_value | §3.3 | Closures and function values
`fn(x : Int) -> Int { x + 1 }`; parameter types may be omitted when the expected type is known. Function types: `(Int) -> Bool`. Closures capture immutable bindings by value; top-level `fn`s without `mut` params are values. No `=>` lambdas.

### mut_params | mut,inout,mut_self | §3.4 | `mut` (in-out) parameters
  fn bump(mut c : Counter, by : Int) -> Unit { c.n = c.n + by }
  bump(mut c, 2)     // place rooted at `let mut`: x, x.f, a[i]
Written fields must be `mut`. Overlapping places in one call are `E_VERIFY_ALIASING`. `mut self` methods are called `recv.m()`.

### #into | into,conversion | §3.4 | `into` parameters and `#into` converters
`#into pub fn Meters::from_int(v : Int) -> Meters` (or `Src::to_x(self : Src)`) lets `fn walk(into d : Meters)` accept `walk(5)`. Single hop, looked up in Target's and Src's packages (`E_AMBIGUOUS_INTO`, `E_INVALID_INTO`).

### .Variant | leading_dot,dot_variant | §3.3 | Leading-dot variants
With a known expected enum/`Option`/`Result` type: `let c : Color = .Red`, `draw(mode=.Fill)`, patterns `.Red =>`.

### import | imports,package,pion.toml | §6 | Packages and imports
`import "json"` then `json::parse(...)`; `import "x" as y`. Packages are `pion.toml` directories (`pionc add`, `pion.lock`). `*_test.pion` files may import `[dev-dependencies]` (`E_DEV_DEPENDENCY_IMPORT`). `E_UNKNOWN_PACKAGE`, `E_IMPORT_CYCLE`.

### test | tests,debug_assert,bench,bench_loop | §3.2 | `test` and `bench` blocks
`test "adds" { debug_assert(add(1, 2) == 3, "add") }` runs under `pionc test` (0 bytes in builds). `bench "sum" { let xs = mk(); bench_loop { sum(xs) } }` runs under `pionc bench` (`E_BENCH_LOOP_*`).

## types — Types, structs, enums, traits, Send

### struct | structs,fields,priv | §3.2 | Structs
`pub struct P { x : Int, mut y : Int }`; `P::{ x: 1, y: 2 }`, shorthand `P::{ x, y }`, update `P::{ ..p, y: 5 }`. Only `mut` fields are assignable; `priv` hides a field (`E_PRIVATE_FIELD`).

### val_struct | val,value_struct | §3.2 | `val struct`
No `mut` fields, all fields `Send`; stored flat in arrays (no per-element allocation). Plain `struct` is a heap reference.

### enum | enums,variant,adt | §3.2 | Enums
`pub enum Shape { Circle(Double)  Rect(Double, Double)  Empty }`; `Shape::Circle(1.0)`; generic `enum Tree[T] { ... }`. `E_UNKNOWN_VARIANT`.

### generics | generic,bounds | §3.2 | Generics
`fn f[T : Show](x : T) -> T`, `struct Box[T] { v : T }`; monomorphized.

### trait | traits,impl,interface | §3.2 | Traits and impls
  pub trait Show { show(self : Self) -> String }
  impl Show for Item { fn show(self : Item) -> String { self.id.to_string() } }
`E_TRAIT_NOT_IMPLEMENTED` (edit adds an `impl` skeleton), `E_TRAIT_METHOD_MISSING`, `E_TRAIT_METHOD_SIGNATURE`, `E_UNKNOWN_TRAIT`. `#derive(Eq)` gives structural `==`.

### dyn | dyn_trait | §3.2 | `dyn Trait`
Trait objects in params, fields, `Array[dyn T]`; convert implicitly or `x as dyn T`. Object-safe traits only; `!Send`, no `==`.

### Send | send,not_send | §1 | Send
`Send`: scalars, `String`, `World`, `ImmArray`/`Channel` of `Send`, `Mutex[T]` (T `Send`, or an `Array`/`Map` of `Send`), `AtomicInt`, immutable structs/enums of `Send` fields. `!Send`: structs with `mut` fields, `Array`, `FixedArray`, `Map`, `Bytes`, `dyn Trait`. Capturing `!Send` in `spawn` or sending it is `E_NOT_SEND`: use `Mutex::new`, `AtomicInt`, immutability or `move`.

## verify — `#verify` and Lean 4 extraction

### #verify | verify,verify_opaque,formal | §3.4 | `#verify` functions
`#verify pub fn f(x : Int) -> Int { x + 1 }`; also methods, `#verify impl`, `#![verify]` (file); `#verify_opaque` opts out (a Lean axiom).

### allowed | subset,supported | §3.5 | Allowed in `#verify`
`mut` params, loops, recursion, structs/enums/traits/generics, integers, `String`, `Option`/`Result`, containers, tuples; `Double` only as bits (`Double::from_bits`, `to_bits`).

### forbidden | unsupported,float,closures,world | §3.4 | Banned in `#verify`
`E_VERIFY_UNSUPPORTED`: `World`, `Ptr`, `Scope`, `Channel`, `Mutex`, `AtomicInt`, `Float`, `dyn Trait`; `Double` literals/arithmetic/comparison; `physical_equal`, `black_box`. Unmarked callees: `E_VERIFY_UNVERIFIED_CALLEE`. Closures capture only immutable Copy values (`E_VERIFY_CLOSURE_CAPTURE`). Prefer data in/out over callbacks, `Int64` ms over `Double` time.

### ownership | move,borrow,unique | §3.4 | Moves and borrows of Unique values
Containers and `mut`-field structs are Unique: no use after move (`E_VERIFY_MOVE`); non-`mut` params are read-only, `.copy()` them (`E_VERIFY_BORROW_ESCAPE`, `E_VERIFY_MUT_ESCAPE`).

### extract-lean | extract,lean4,aeneas | §3.5 | Lean 4 extraction
`pionc extract-lean --out lean_out .` writes Lean 4 over `Aeneas.Std` + `PionLean`. Not extractable (`E_EXTRACT_UNSUPPORTED`): closures, interpolation, `as`, unmodelled builtins (`Array::sort`), `Byte`/`Int8` shifts. Gate: `sh scripts/test-lean.sh <pionc>`.

## builtins — Built-in type methods

### Int | Int64,UInt,UInt64,Int8,Byte,Char | §3.3 | Integer, Byte and Char methods
Conversions are explicit (`to_int64()`, `to_double()`); `to_string(radix=16)`; `Int::unsafe_to_char()`.

### Double | Float,math | §3.3 | Double / Float methods
`to_int()` saturates (NaN -> 0); `Double::from_bits(Int64)` / `to_bits()` are `#verify`-safe.

### String | str | §4.2 | String (UTF-8, immutable)
`length()` counts bytes; `index_of(s) -> Int` (-1 if absent); `split(sep) -> Array[String]`; `to_int() -> Option[Int]`; `view(s, e) -> StrView`. Concatenate with `+` or `StringBuilder`.

### StringBuilder | sb,builder | §4.2 | StringBuilder
`StringBuilder()`, `StringBuilder::with_capacity(n)`.

### Array | vec,list | §4.2 | Array[T]
`[1, 2]`, `Array::new()`, `Array::with_capacity(n)`, `Array::make(n, v)`; `a[i]` bounds-checked; `pop() -> Option[T]`; `sort()` on `Int`/`Int64`/`String`.

### FixedArray | fixed_array | §3.3 | FixedArray[T]
`FixedArray::make(n, v)`, `FixedArray::makei(n, f)`, `FixedArray::from_array(a)`.

### ImmArray | immutable_array | §3.3 | ImmArray[T]
Immutable, `Send`: `ImmArray::from_array(a)` or `a.to_imm()`.

### Map | hashmap,dict | §3.3 | Map[K, V]
`Map([("a", 1)])`, `Map::new()`; `get(k) -> Option[V]`; keys: `String`, scalars, unit enums, small scalar tuples (`E_MAP_KEY_TYPE`).

### Bytes | StrView,BytesView | §4.2 | Bytes and views
`Bytes::new(len)`; views are zero-copy slices.

### Channel | chan | §3.3 | Channel[T]
`Channel::new(cap)`; `send(v) -> Bool`; `recv() -> Option[T]` (None once closed and drained); `try_recv() -> Result[Option[T], Unit]`.

### Mutex | lock | §3.3 | Mutex[T]
`Mutex::new(v)`; `with_lock(fn(v) { ... })`, or `lock()` / `set(v)` / `unlock()`.

### AtomicInt | atomic | §3.3 | AtomicInt
`AtomicInt::new(v)`; `fetch_add(d)` returns the old value.

### Option | some,none | §3.3 | Option[T]
`Some(v)` / `None`; use `match`, `is`, `?` or `unwrap_or(d)` (no `unwrap()`).

### Result | ok,err | §3.3 | Result[T, E]
`Ok(v)` / `Err(e)`; `?` propagates; `unwrap_or(d)`.


## errors — Diagnostic codes (examples: docs/diagnostics.md)

### E_ARITY | - | §3.3 | Wrong argument count for a built-in method
### E_ARITY_MISMATCH | - | §3.3 | Wrong argument count; built-in constructors take one positional argument
### E_AMBIGUOUS_INTO | - | §3.4 | Several `#into` converters match; remove one
### E_INVALID_INTO | - | §3.4 | `#into` must be `Target::from_x(v : Src)` or `Src::to_x(self : Src)` on a local type
### E_BENCH_LOOP_CONTEXT | - | §3.2 | `bench_loop` must be a direct statement of a `bench`
### E_BENCH_LOOP_DUPLICATE | - | §3.2 | Only one `bench_loop` per `bench`
### E_BENCH_LOOP_CONTROL_FLOW | - | §3.2 | return/break/continue may not leave `bench_loop`
### E_DEV_DEPENDENCY_IMPORT | - | §6 | Dev-dependency imported outside `*_test.pion`
### E_DUPLICATE_C_SYMBOL | - | §6 | Two packages export the same `extern "C"` symbol
### E_DUPLICATE_PACKAGE | - | §6 | Package name used twice in the workspace
### E_DUP_DEF | duplicate | §6 | Something is defined twice; rename one
### E_IMPORT_CYCLE | - | §6 | Cyclic package dependency; split out the shared code
### E_UNKNOWN_PACKAGE | - | §6 | Package not declared in `pion.toml` (`pionc add`)
### E_INTERNAL_STUB | - | §6 | `.pionstub` round-trip failure under `PION_STRICT_STUB=1` (compiler bug)
### E_INVALID_ARGS | - | §5 | Bad command-line arguments (see `pionc --help`)
### E_INVALID_MANIFEST | - | §6 | Unreadable or invalid `pion.toml`
### E_REGISTRY_DISABLED | - | §6 | `$PION_REGISTRY=off` and no `--registry`/`--path`/`--git`
### E_REGISTRY_UNREACHABLE | - | §6 | Registry fetch failed or no offline mirror
### E_REGISTRY_INVALID_CATALOG | - | §6 | Malformed registry `catalog.json`
### E_MAP_KEY_TYPE | - | §3.3 | Map key must be `String`, a scalar, a unit enum or a small scalar tuple/struct
### E_PARSE | syntax_error | §3.1 | Syntax error (check braces, `[T]` generics, foreign syntax)
### E_PRIVATE_FIELD | - | §3.2 | `priv` field used from another package
### E_PROFILE_STRIPPED | - | §5.9 | `--profile` with a strip flag (`-s`, `-S`, `-x`, `--strip-all`, `-Wl,-x`, also via `PION_LDFLAGS`); remove it
### E_PROFILE_UNSUPPORTED_TARGET | - | §5.9 | No profiling on Windows targets (nor counters on `wasm32`)
### E_PROFILE_RT_CONFLICT | - | §5.9 | `PION_RT_LIB` set without `PION_RT_PROF_LIB` under `--profile`
### E_PROFILE_RT_MISSING | - | §5.9 | `libpionrt_prof.a` not found; reinstall
### E_TEMP_DATA_PTR | - | §4.2 | Temporary passed to `*_data_ptr`; bind it to a local
### E_TRAIT_METHOD_MISSING | - | §3.2 | `impl` lacks a trait method
### E_TRAIT_METHOD_SIGNATURE | - | §3.4 | `impl` method differs from the trait (types or `mut`)
### E_UNKNOWN_TRAIT | - | §3.2 | Unknown or unimported trait
### E_UNKNOWN_VARIANT | - | §3.2 | Enum has no such variant
### E_USE_AFTER_MOVE | moved | §1 | Value used after `move`; copy it first
### E_DOCS_NOT_FOUND | - | §5.11 | `pionc docs` found nothing; try `pionc docs search <word>`
### E_WASM_IMPORT_CONFLICT | - | §4.4 | Conflicting `#wasm_import` bindings for one symbol
### E_EXTRACT_UNSUPPORTED | - | §3.5 | Not extractable to Lean (closures, interpolation, `as`, unmodelled builtins)

## cli — `pionc` commands

### check | - | §5.1 | pionc check
`--json` diagnostics carry `code`, `fixit`, `edits`; `--fix` applies them.

### lint | - | §5.6 | pionc lint

### query | - | §5.2 | pionc query
Definitions, signatures, call graph, package graph as JSON; use before refactoring.

### emit-sig | - | - | pionc emit-sig

### build | - | §6 | pionc build
Native binary, `.o`, staticlib, cdylib or `.wasm` via the global CAS; `--release` strips `debug_assert`.

### run | - | §5.10 | pionc run
Build and run; `-e '<code>'` / `-` run a script.

### diag | - | - | pionc diag

### profile | - | §5.9 | pionc profile

### bench | - | §5.8 | pionc bench
Time `bench` blocks (`--save`/`--compare` baselines, ±3% noise band); `--profile` samples only `bench_loop`.

### fmt | - | - | pionc fmt

### test | - | §5.3 | pionc test

### doc | - | §5.4 | pionc doc
Public API of your packages; not this quick reference.

### docs | - | §5.11 | pionc docs

### extract-lean | - | §5.5 | pionc extract-lean

### init | - | - | pionc init

### fetch | - | §6 | pionc fetch

### add | - | §6 | pionc add

### remove | - | §6 | pionc remove

### update | - | §6 | pionc update

### search | - | §6 | pionc search
Search the package registry; reuse packages before writing parsers or codecs.

### doctor | - | - | pionc doctor

### cache | - | §6 | pionc cache

### clean | - | §6 | pionc clean

### version | - | - | pionc --version

### help | - | - | pionc --help

## world — `World`, `#no_io`, threads, Wasm plugins

### World | capability,io,main,fs,files,env,args | §1 | The `World` capability
IO needs an explicit `World`: `pub fn main(world : World) -> Int { io_println(world, "hi"); 0 }`. Without one in scope: `E_CAPABILITY_MISSING` (edit adds `world : World`). Keep domain logic `World`-free. `fs_read(world, p) -> Result[String, String]`, `env_get(world, k) -> Option[String]`.

### #no_io | no_io,render_thread | §1 | `#no_io` / `#render_thread`
No `World`, IO or `scope` inside (`E_NO_IO_VIOLATION`); move IO to a worker behind a `Channel`.

### scope | spawn,threads,concurrency | §3.3 | `scope` / `spawn`
`scope(world, fn(s : Scope) -> Unit { spawn(s, fn() -> Unit { let _ = ch.send(1) }) })` runs OS threads and joins them. Captures must be `Send`; synchronize with `Channel`/`Mutex`/`AtomicInt`, never `sleep_ms`.

### wasm-plugin | wasm,wasm32,wasm_import | §4.4 | Wasm32 plugins
`--target wasm32 --wasm-plugin`: no JS glue; exports `memory`, `extern "C" fn` bodies, `pion_plugin_alloc`/`pion_plugin_free`; imports via `#wasm_import("host", "f")`.

### ffi | extern,c,ptr | §4.2 | C FFI
`extern "C" fn f(p : Int) -> Int = "c_sym"`; `Ptr`, `ptr_alloc`, `cstr_to_str`; link with `-l <lib>`.
