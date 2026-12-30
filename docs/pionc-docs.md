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
  - world: the `world-builtins` entry gives the signature and one line of every
    `World`-gated builtin, checked against the table the compiler checks calls with
    (`world_builtin_sig`), and becomes one entry per builtin;
  - std: one entry per `std/<pkg>` (the first sentence of its SPEC.md §7 item and
    every `pub` name); `pionc docs <pkg>::<name>` adds the full signatures at run
    time from the toolchain's `std` directory. The topic has no curated entries.
Every `§N.N` reference must name a SPEC.md heading and every `Type::method` must exist.
After editing, run `python3 scripts/gen-docs-index.py` (CI runs it with `--check`).

Format: `## <topic> — <title>` starts a topic; `### <key> | <aliases,...> | <§ref or -> | <title>`
starts an entry; the lines up to the next heading are its body.
-->

## syntax — Declarations and expressions

### fn | function,functions,params | §3.2 | Functions and parameters
Explicit param/return types:
  pub fn area(w~ : Int, h~ : Int = 1, scale? : Int) -> Int { w * h }
- `w~` labeled (`f(w=3)`), `p : T = d` default, `opt? : T` is `Option[T]` inside.
- Methods `fn Type::m(self : Type) -> R` (`v.m()`); statics `Type::new(...)`. `pub` exports (`alias::f`).

### let | let_mut,mut,assignment,const | §3.3 | Bindings and assignment
`let x = 1`, `let mut n : Int = 0`, `n += 1`, `let (a, _) = t`, `t.0`; top-level `let` constants.

### literals | int,int64,string,char,byte,raw_string | §3.1 | Literals and strings
`42` Int (32-bit), `42L` Int64, `42U` UInt, `3.14` Double, `1.5f` Float, `b'a'` Byte, `'a'` Char; UTF-8 `"x=\{e}"`; raw lines `#|`.

### control_flow | if,while,for,loop,break,continue,guard | §3.3 | if / while / for / guard
`if c { a } else { b }` expr; `for i in 0..n` (`0..=n` closed), `for i, x in arr`, `while c { }`, `guard n > 0 else { return 0 }`. No tuple pattern in `for`: `for p in pairs { let (a, b) = p }`. See `closures`.

### match | pattern,patterns,is,exhaustive | §3.3 | match, patterns, `is`
`match v { Some(s) if s != "" => 1, _ => 0 }`, exhaustive (`E_NON_EXHAUSTIVE`); `if v is Some(x) { }` binds.

### ? | try,question_mark,error_propagation | §3.3 | Postfix `?`
`r?`: `Result[T, E]` in `Result[_, E2]` fn (single-hop `#into` on `E`), `Option[T]` in `Option[_]`, `#try` enum in the same enum (§3.8). Discarded `Result`: `E_UNHANDLED_RESULT` (`let _ = r`).

### closures | closure,lambda,fn_value | §3.3 | Closures and function values
`fn(x : Int) -> Int { x + 1 }`; `(Int) -> Int`; captures immutable bindings by value, shares a `let mut` and so the `i` of `for i = 0; ...`: `for i in 0..<n` has one a round. Cannot call itself: write a top-level `fn`.

### tags | jsx,element,component,attribute | §3.3 | `<Tag ... />`
`<Card title="a" n={2} open on_press=>{ save() }>...</Card>` calls `Card(parent, title="a", n=2, open=true, on_press=fn() { save() }, children=fn(p) { ... })`; `in={v}` names another `parent`.

### async | await,callback,continuation,async_fn | §3.8 | `async fn`, `async k`, `.await`
Straight code over callbacks; no future type, no runtime.
  fn Timer::sleep(self : Timer, ms : Int, async k : () -> Unit) -> Unit { ... } // calls `k` once, now or later
  async fn load(t : Timer, n : Int) -> Int { t.sleep(5).await; n + 1 }          // is fn load(t, n, k : (Int) -> Unit) -> Unit
  load(t, 1, fn(r) { ... })                                                     // start it from plain code
- `.await` only in `async fn` / `async fn(x : T) -> R { ... }` bodies, on a direct async call (`E_ASYNC`). Unmarked callback: `(fn(k) { old(a, k) }).await`.
- No `mut` parameter; no `Scope`, bare `lock()` or later `move x` across a wait. Retry with a loop, not self-await.
- A named `Strong` lives at least to the end of its block, maybe until the next wait.
- More ways out than `Err`: `?` on a `#try` enum (`pionc docs '#try'`).

### #try | try_enum,exit | §3.8 | `#try` enums
`#try enum Exit[X] { Done(X), Failed(String), Stopped }`: `e?` gives the first variant's value and returns the others as they are. Discarding one is `E_UNHANDLED_RESULT`.

### mut_params | mut,inout,mut_self | §3.4 | `mut` (in-out) parameters
  fn bump(mut c : Counter, by : Int) -> Unit { c.n = c.n + by }
  bump(mut c, 2) // place at `let mut`: x, x.f, a[i]
Written fields need `mut`. Overlap: `E_MUT_ALIASING`. `mut self`: `recv.m()`.

### move_params | move,transfer | §3.4 | `move` parameters
  fn commit(m : Mutex[Array[Int]], move v : Array[Int]) -> Unit { m.set(move v) }
Caller passes `Send`, fresh, or `move x` (`E_NOT_SEND`); body owns it. No `mut`/`into`/default/`self`, fn value, or `dyn`-safe.

### #into | into,conversion | §3.4 | `into` parameters and `#into`
`#into pub fn M::from_int(v : Int) -> M` lets `fn walk(into d : M)` take `walk(5)` (single hop).
Generic targets bind from result: `fn f[K : Eq](into k : Live[K])` takes `f("a")` (`K = String`).
Unknown leading-dot arg reaches the one converter source that has it (`into a : Live[Align]` takes `.Center`).

### .Variant | leading_dot,dot_variant | §3.3 | Leading-dot variants
With expected enum/`Option`/`Result` type: `let c : Color = .Red`, `draw(mode=.Fill)`, `.Red =>`.

### import | imports,package,pion.toml | §6 | Packages and imports
`import "json"` (`json::parse(...)`), `import "x" as y`; deps in `pion.toml` (`pionc add`).
Stdlib (`os`, `proc`, `json`, `http`, `tls`, ...) ships with pionc: `os = { std = true }` (`pionc add --std os`), no git rev, works `--offline`.

### pub_use | use,reexport,re-export,facade,renamed,deprecated | §3.2 | `pub use` re-exports
`import "a"`; `pub use a::Foo` / `pub use a::Foo as Bar`. Downstream `b::Bar` is `a::Foo` (same type, no wrapper or `import "a"`). One `pub` symbol per line; no `*` or bare `use`.
`#![renamed("Old", "New")]`: errors name `New`.

### embed | include_str,include_bytes,pkg_version,build_define,go_embed,ldflags,version | §3.3 | Compile-time files and build info
Whole top-level `let` initializer only (`E_EMBED_CONTEXT`): `let HELP : String = include_str("help.txt")`, `let LOGO : ImmBytes = include_bytes("logo.png")` (literal pkg-local source-relative paths), `let VERSION : String = pkg_version()` (calling pkg's `[package] version`; read in exe, pass to libs), `let SHA : Option[String] = build_define("GIT_SHA")` (`pionc build|run|test -D GIT_SHA=$(git rev-parse HEAD)`).
- Immortal data resolved post-typecheck, usable anywhere. Cache keys include contents, version, and read `-D` values. User defs shadow builtins.

### test | tests,assert,debug_assert,bench,bench_loop | §3.2 | `test` and `bench` blocks
`pionc test`: `test "t" { assert(f() == 3, "f") }`. Non-keyword shadowable `assert(cond[, msg])` (lazy `msg`) stays in `--release`; `debug_assert` stripped. `test "io" (w : World) { ... }` gets test binary's `World` (other params: `E_TEST_PARAMS`). `pionc bench`: `bench "b" { bench_loop { f() } }`.

## types — Types, structs, enums, traits, Send

### struct | structs,fields,priv | §3.2 | Structs
`pub struct P { x : Int, mut y : Int }`; `P::{ x: 1, y: 2 }`, `P::{ x, y }`, `P::{ ..p, y: 5 }`. Only `mut` fields assignable; `priv` hides (`E_PRIVATE_FIELD`).

### val_struct | val,value_struct | §3.2 | `val struct`
No `mut` fields, all `Send`; flat in arrays (no per-elem alloc). Plain `struct` is heap-ref.

### enum | enums,variant,adt | §3.2 | Enums
`pub enum Shape { Circle(Double)  Rect(Double, Double)  Empty }`; `Shape::Circle(1.0)`; generic `enum Tree[T] { ... }`. `E_UNKNOWN_VARIANT`.

### generics | generic,bounds | §3.2 | Generics
`fn f[T : Show](x : T) -> T`, `struct Box[T] { v : T }`; monomorphized.

### trait | traits,impl,interface | §3.2 | Traits and impls
  pub trait Show { show(self : Self) -> String }
  impl Show for Item { fn show(self : Item) -> String { self.id.to_string() } }
`E_TRAIT_NOT_IMPLEMENTED` (edit adds `impl` stub), `E_TRAIT_METHOD_MISSING`, `E_TRAIT_METHOD_SIGNATURE`, `E_UNKNOWN_TRAIT`. `#derive(Eq)` gives structural `==`.
Static (no `self`): `trait FromArg { fn parse_arg(s : String) -> Option[Self] }`; call via `[T : FromArg]` or impl target; not values (wrap in closure) or `dyn`-safe.
Impl repeats trait labels/`opt?` (`fn fmt(self : Self, width~ : Int, pre? : String)`); trait calls use named args; omitted `opt?` is `None`. No default args on trait methods (`E_TRAIT_METHOD_SIGNATURE`): use `opt?` + `unwrap_or`.

### derive | json,show,fromtree,serialize,deserialize,debug,#json | §3.2 | `#derive(Json, Show, FromTree)`
  import "json" // { std = true }; Show: "fmt"
  #derive(Json, Show)
  pub struct Conf { #json(rename = "listen-addr") addr : String  #json(default = 8080) port : Int  verbose : Option[Bool] }
`json::to_string(c)`, `let c : Conf = json::from_str(text)?` (`$.port: expected integer (Int), found string`), `fmt::show(c)`. Field: `rename`, `default = <expr>`, `skip`, `omit_default`; type: `rename_all`, `tag`, `content`. Enums: `"Empty"`, `{"Circle":1.5}`, `{"Rect":[1.0,2.0]}`. Generic: `v.to_json_string()`, `T::from_json_str(text)`, `v.show_string()`; arrays: `json::array_to_string`, `array_from_str`.
`FromTree`: `T::read_tree(Some(node), prev)` (`json::TreeNode`), reuses `prev`.

### dyn | dyn_trait | §3.2 | `dyn Trait`
Trait objects; `x as dyn T`; object-safe only; `!Send`.

### Send | send,not_send | §1 | Send
`!Send`: `mut`-field structs, `Array`, `FixedArray`, `Map`, `Bytes`, `dyn Trait`, `Strong`/`Weak`/`Scope` (even with `move`); immutable types, `Mutex[T]`, `Channel`, `AtomicInt` are `Send`. `!Send` in `spawn`: `E_NOT_SEND` (use `Mutex::new`, `AtomicInt`, or `move`).

## lean — Lean 4 extraction and proofs

### extract-lean | extract,lean4,aeneas,formal,verify | §3.5 | Translate a package to Lean 4
`pionc extract-lean --out lean_out .` writes every function, method and constant of the package and all it reaches, no marks needed: types `Pt/<Pkg>.lean`, functions `Px/<Pkg>.lean`. Ordinary builds do not change. Gate: `sh scripts/test-lean.sh <pionc>`.

### model | heap,semantics,world,float,threads | §3.5 | What the translation means
Functions run in `PionM` over a heap (`lean/PionLean/Sem`): objects, closures, `World`, `extern "C"`, panics and threads included. Left open, as parameters of the model: `Double`/`Float` arithmetic, `physical_equal`, what the outside world and C answer.

### proofs | theorem,refines,refinement,prefine | §3.5 | Prove a function
State a pure Lean function, prove `Refines Γ H (model a) (Px.pkg.f a') (Ok W S H)` by `prefine` (`PionLean.Refine`), then prove theorems about the model.

## builtins — Built-in type methods

### Int | Int64,UInt,UInt64,Int8,Byte,Char | §3.3 | Integer, Byte, Char methods
Explicit casts (`to_int64()`, `to_double()`); `to_string(radix=16)`; `Int::unsafe_to_char()`. `Bool::to_int()` / `to_uint64()` branchless.

### Double | Float,math | §3.3 | Double / Float methods
`to_int()` saturates (NaN->0); `Double::from_bits(Int64)` / `to_bits()` keep every bit.

### String | str | §4.2 | String (UTF-8, immutable)
`length()` in bytes; `index_of(s)` -1 if absent; `to_int() -> Option[Int]`.

### StringBuilder | sb,builder | §4.2 | StringBuilder
`StringBuilder()`, `StringBuilder::with_capacity(n)`.

### Array | vec,list | §4.2 | Array[T]
`[1, 2]`, `Array::new()`, `Array::make(n, v)`; `pop() -> Option[T]`, `remove(i) -> T`, `insert(i, v)`, `index_of(v) -> Option[Int]`. No `map`, `filter`: write a `for` loop. `sort()` (`Int`/`Int64`/`String`; int introsort, worst `O(n log n)`).

### FixedArray | fixed_array | §3.3 | FixedArray[T]
`FixedArray::make(n, v)`, `FixedArray::makei(n, f)`, `FixedArray::from_array(a)`.

### ImmArray | immutable_array | §3.3 | ImmArray[T]
Immutable, `Send`: `ImmArray::from_array(a)` / `a.to_imm()`.

### Map | hashmap,dict | §3.3 | Map[K, V]
`Map([("a", 1)])`, `Map::new()`; `get(k) -> Option[V]`.

### Bytes | StrView,BytesView,ImmBytes,ImmBytesView | §4.2 | Bytes and views
`Bytes::new(len)`, zero-copy views. On `Bytes` only, `write_*(off: Int, v: T) -> Unit` mirrors `read_*(off) -> T`. Bounds trap before mmap protection.

### Channel | chan | §3.3 | Channel[T]
`Channel::new(cap)`, `send(v) -> Bool`, `try_send(v) -> Result[Bool, Unit]` (`Ok(true)` sent, `Ok(false)` closed, `Err(())` full; `try_send(move x)` drops `x` on fail), `recv() -> Option[T]` (`None` closed+drained), `try_recv() -> Result[Option[T], Unit]`, `try_drain(dst, max) -> Result[Int, Unit]` (one lock; empty: `Ok(0)` open, `Err(())` closed).

### Mutex | lock | §3.3 | Mutex[T]
`Mutex::new(v)`; `with_lock(fn(v) { ... })` (result can't reach `v`), `update(fn(v) { ... })`, `replace(new_v) -> T` (returns old), `replace_with(fn(v) { (new_v, r) }) -> R` (`r` may be `v`), `lock()`/`set(v)`/`unlock()`/`unlock(v)`; guards `mut`-field structs with `Send`/shareable fields.

### Strong | rc,owner,handle | §3.3 | Strong[T]
Single-thread, no IO. `Strong::new(node)`, `get() -> T`, `downgrade() -> Weak[T]`. Last drop invalidates weak refs.

### Weak | weak_ref,weakref,cycle,parent | §3.3 | Weak[T]
Non-owning link: `upgrade() -> Option[T]`, `is_alive() -> Bool`, `Weak::empty() as Weak[T]` (dead).
  let me = s.downgrade()
  node.on_tick = fn() { if me.upgrade() is Some(n) { n.tick() } }

### AtomicInt | atomic | §3.3 | AtomicInt
`AtomicInt::new(v)`; `fetch_add(d)` returns old.

### Option | some,none | §3.3 | Option[T]
`Some(v)`/`None`; `match`, `is`, `?`, `unwrap_or(d)` (no `unwrap()`).

### Result | ok,err | §3.3 | Result[T, E]
`Ok(v)`/`Err(e)`; `?`, `unwrap_or(d)`.

### simd_f32 | simd,simd_lerp_f32,simd_add_scaled_sum_f32,simd_floor_sum_update_f32,lerp | §4.2 | Float SIMD over `Ptr`
`simd_lerp_f32(dst,a,b,w,n)`: `(a+a*-w)+b*w`; `simd_add_scaled_sum_f32(dst,base,l,r,k,n)`: `base+(l+r)*k`; `simd_floor_sum_update_f32(dst,base,l,r,bias,k,subtract,n)`: `base +/- floor(((l+r)+bias)*k)` (skip zero bias).
`fixed_array_data_ptr(a)`, `n` floats (negative traps). IEEE, no FMA, NaN `0x7fc00000`. In-place ok; partial overlap forward.

### simd_crc32 | simd,crc32,crc32c,simd_crc32_ieee_bytes,simd_crc32_ieee_imm_bytes,simd_crc32c_bytes,simd_crc32c_imm_bytes | §4.2 | CRC-32 (IEEE, Castagnoli)
`simd_crc32_ieee_bytes` (`0xEDB88320U`), `simd_crc32c_bytes` (`0x82F63B78U`): update UInt over `[start,end)` from `0U`. `_imm_bytes`: ImmBytes.

### simd_find | simd,simd_find_byte_bytes,simd_find_byte_str,simd_find_any2_bytes,simd_find_any2_str,simd_find_any3_bytes,simd_find_any3_str,simd_find_any4_bytes,simd_find_any4_str,simd_find_ascii_special2_bytes,simd_find_ascii_special2_str,simd_find_ctrl_or2_bytes,simd_find_ctrl_or2_str,simd_find_bytes,simd_find_str,simd_mismatch_bytes,simd_cmp_bytes,simd_count_chars_bytes,simd_find_range_bytes,simd_count_ones_u64,memchr,memmem,memcmp,find | §4.2 | SIMD byte search, compare
`simd_find_*_{bytes,str}(data,start,end,...)`: first in `[start,end)` or -1 (`byte`, `any2/3/4`, `ascii_special2` also <32/>=128, `ctrl_or2` also <32; `simd_find_*` substring, empty->start).
`simd_mismatch_bytes(a,a0,a1,b,b0,b1)`: common prefix; `simd_cmp_bytes`: unsigned -1/0/1; `simd_find_range_bytes`: find `b` in `a`; `simd_count_chars_bytes(a,a0,a1)`: UTF-8 chars (any bytes/String/view); `simd_count_ones_u64(w,a,b)`: set bits.
Bad ranges panic; `_bytes` takes ImmBytes.

### simd_blocks | simd,blake3,teddy,csv,simd_blake3_hash4_chunks,simd_blake3_hash4_chunks_batch,simd_teddy_find1_bytes,simd_teddy_find2_bytes,simd_csv_masks_bytes | §4.2 | Block SIMD: BLAKE3, Teddy, CSV
`simd_blake3_hash4_chunks(key,data,off,ctr,flags,out_cvs)`: 4x1024B BLAKE3 CVs into 32 `UInt`s (`key` >= 8, `data` >= off+4096).
`simd_blake3_hash4_chunks_batch(key,data,off,n_groups,ctr,flags,out_cvs)`: `n_groups` x 4x1024B BLAKE3 CVs into `32*n_groups` `UInt`s (`key` >= 8, `data` >= off+4096*n_groups).
`simd_teddy_find{1,2}_bytes(hay,start,end,masks)`: 1B/2B Slim Teddy prefilter (`masks` >= 32/64B), first index or -1.
`simd_csv_masks_bytes(data,start,end,delim,quote,od,oq,ol,oc)`: 64B block bitmasks (`delim`,`quote`,LF,CR), returns blocks written.


## errors — Diagnostic codes (docs/diagnostics.md)

### E_AMBIGUOUS_INTO | - | §3.4 | Multiple `#into` match; remove one
### E_INVALID_INTO | - | §3.4 | Use `Target::from_x(v : Src)` or `Src::to_x(self : Src)` on local type
### E_BENCH_LOOP_CONTEXT | - | §3.2 | `bench_loop` must be direct in `bench`
### E_BENCH_LOOP_DUPLICATE | - | §3.2 | One `bench_loop` per `bench`
### E_BENCH_LOOP_CONTROL_FLOW | - | §3.2 | No return/break/continue out of `bench_loop`
### E_CACHE_FP | - | §6 | Unreadable `qbe`/`libpionrt.a`/`libpionrt_simd.a`; fix perms
### E_DEV_DEPENDENCY_IMPORT | - | §6 | Dev-dep imported outside `*_test.pion`
### E_TEST_BUILD_BIN_NO_MAIN | - | §5.3 | `[test] build_bin = true` needs `fn main`
### E_DUPLICATE_C_SYMBOL | - | §6 | Two pkgs export same `extern "C"` symbol
### E_DUPLICATE_PACKAGE | - | §6 | Duplicate pkg name in workspace
### E_IMPORT_CYCLE | - | §6 | Package cycle; extract shared code
### E_UNKNOWN_PACKAGE | - | §6 | Pkg missing in `pion.toml` (`pionc add`)
### E_INTERNAL_STUB | - | §6 | `.pionstub` round-trip fail (`PION_STRICT_STUB=1`, compiler bug)
### E_INTERNAL_STUB_LOC | - | §6 | Upstream `.pionstub` lacks `/*@loc*/` (compiler bug)
### E_EMBED_ARG | - | §3.3 | Needs string literal, `[A-Za-z_][A-Za-z0-9_]*` key, or no arg (`pkg_version()`)
### E_EMBED_CONTEXT | - | §3.3 | Top-level `let` initializer only (`let NAME : T = include_str("...")`)
### E_EMBED_ESCAPE | - | §3.3 | Pkg-local relative path only; no absolute/`..`/symlink escape
### E_EMBED_INTERNAL | - | §3.3 | Compile-time requests drifted for same sources (compiler bug)
### E_EMBED_INVALID_UTF8 | - | §3.3 | Non-UTF-8 `include_str`; use `include_bytes`
### E_EMBED_NOT_FILE | - | §3.3 | Embed needs regular file, not dir
### E_EMBED_NOT_FOUND | - | §3.3 | Missing embedded file (source-relative)
### E_EMBED_NO_VERSION | - | §3.3 | `pkg_version()` needs `pion.toml`
### E_EMBED_PATH | - | §3.3 | Empty, NUL, or `\` in embed path; use `/`
### E_EMBED_TOO_LARGE | - | §3.3 | >16 MiB (`include_str`) or >256 MiB (`include_bytes`), incl growth; load at runtime
### E_INVALID_ARGS | - | §5 | Bad CLI args (`pionc --help`)
### E_INTERNAL_ARTIFACT_INPUT | - | §5 | CAS `.pionstub`/`.pionsig` passed; use `.pion` or pkg dir
### E_INVALID_MANIFEST | - | §6 | Invalid/unreadable `pion.toml`
### E_REGISTRY_DISABLED | - | §6 | `$PION_REGISTRY=off`, no `--registry`/`--path`/`--git`
### E_REGISTRY_UNREACHABLE | - | §6 | Registry fetch failed; no offline mirror
### E_REGISTRY_INVALID_CATALOG | - | §6 | Malformed `catalog.json`
### E_STD_NOT_FOUND | - | §6 | `{ std = true }`, no stdlib beside pionc; reinstall or set `PION_SRC`
### E_STD_UNKNOWN_PACKAGE | - | §6 | Unknown std pkg (error lists valid ones)
### E_MAP_KEY_TYPE | - | §3.3 | Key must be `String`, scalar, unit enum, or small scalar tuple/struct
### E_PARSE | syntax_error | §3.1 | Syntax error (braces, `[T]`, foreign syntax)
### E_PRIVATE_FIELD | - | §3.2 | Cross-package `priv` field access
### E_CROSS_NO_TOOLCHAIN | - | §6.1 | No cross/libc-variant C compiler; run `pionc doctor --target <t>`, install Zig (`PION_ZIG`)/cross GCC, or set `CC`
### E_MACOS_MINOS_MISMATCH | - | §6.1 | Runtime needs newer macOS than MACOSX_DEPLOYMENT_TARGET
### E_CROSS_RUNTIME_BUILD | - | §6.1 | Cross runtime build failed; check `pionc doctor --target <t>` or set `AR` (Apple `/usr/bin/ar`, ELF `zig`)
### E_CROSS_C_SOURCE | - | §6.1 | Cross `c_sources` failed; non-libc headers via `--sysroot`/`CC`; `pionc doctor --target <t> <project>` lists native inputs
### E_CROSS_LINK | - | §6.1 | Cross link failed; add `[link.<os>] libs` in target sysroot (Zig has libc only)
### E_DOCTOR_PROJECT | - | §6.1 | `doctor --target <t> <project>`: missing `pion.toml` or load failure
### E_TARGET_LIBC_NEEDS_ZIG | - | §6.1 | `-gnu.X.Y` needs Zig; set `CC=zig` or unset `CC`/`CXX`
### E_TARGET_UNKNOWN | - | §6.1 | Unknown `pionc build --target a,b` / `doctor --target`; use name, `<linux>-gnu.X.Y`, `<linux>-musl`, or triple
### E_BUILD_TARGET_DUPLICATE | - | §6.1 | Duplicate multi-target `--target`
### E_BUILD_OUT_DIR | - | §6.1 | Cannot create multi-target `--out-dir`; use writable dir
### E_DIAG_DEPS_GATE | - | §6.1 | `diag deps` failed (`violations[]`: `not_allowed`, `glibc_too_new`, `macos_too_new`, `not_static`, `not_applicable` lacking `--max-glibc`/`--max-macos`). Lower `--target <t>-gnu.X.Y`, use `-musl`, or widen `--allow`
### E_DIAG_NATIVE_FORMAT | - | §6.1 | `diag native-size`: unreadable/unsupported binary
### E_DIAG_NATIVE_NO_SYMBOLS | - | §6.1 | `diag native-size`: stripped ELF/Mach-O; omit `--strip` or use symbol-free `--max-bytes`. Zig PE: sections only (`"analysis":"partial"`)
### E_DIAG_NATIVE_USAGE | - | §6.1 | Bad `diag native-size` args
### E_DIAG_SIZE_BUDGET | - | §6.1 | `diag native-size --max-bytes N` exceeded; use `--release`/`--strip`, trim deps, or raise N
### E_DIAG_DEPS_FORMAT | - | §6.1 | `diag deps` needs readable ELF64/Mach-O 64/PE
### E_DIAG_DEPS_USAGE | - | §6.1 | Bad `diag deps` args (`--max-glibc` X.Y[.Z])
### E_INSTALL_USAGE | - | §6.1 | Bad `install` args (one source; refs/`--subdir` git only)
### E_INSTALL_SOURCE | - | §6.1 | `install` source unresolved (no `pion.toml`, unknown registry pkg, git fail, `--offline` miss)
### E_INSTALL_BUILD | - | §6.1 | Release build failed (see diagnostics)
### E_INSTALL_WRITE | - | §6.1 | Cannot write `<prefix>/bin`; check `--root`/`PION_INSTALL_ROOT`
### E_PROFILE_STRIPPED | - | §5.9 | Remove strip flag (`-s`, `-S`, `-x`, `--strip-all`, `-Wl,-x`, `PION_LDFLAGS`) with `--profile`
### E_PROFILE_UNSUPPORTED_TARGET | - | §5.9 | No profiling on Windows (nor counters on `wasm32`)
### E_PROFILE_RT_CONFLICT | - | §5.9 | `PION_RT_LIB` set without `PION_RT_PROF_LIB` for `--profile`
### E_PROFILE_RT_MISSING | - | §5.9 | Missing `libpionrt_prof.a`; reinstall
### E_TEMP_DATA_PTR | - | §4.2 | Temp passed to `*_data_ptr`; bind local
### E_TRAIT_METHOD_MISSING | - | §3.2 | `impl` misses trait method
### E_UNKNOWN_TRAIT | - | §3.2 | Unknown/unimported trait
### E_UNKNOWN_VARIANT | - | §3.2 | Unknown enum variant
### E_UNSUPPORTED_TARGET | - | §4.2 | Feature only supported on native targets
### E_DOCS_NOT_FOUND | - | §5.11 | No doc hit; try `pionc docs search <word>`
### E_WASM_IMPORT_CONFLICT | - | §4.4 | Conflicting `#wasm_import` for symbol
### E_EXTRACT_UNSUPPORTED | - | §3.5 | `pionc` could not translate this to Lean: report it

## cli — `pionc` commands

### check | - | §5.1 | pionc check
`--json`: `code`, `fixit`, `edits`. `--fix` applies `"machine"`, leaves `"maybe"` in output. `--include-tests` checks `*_test.pion` with `[dev-dependencies]`; else `unchecked_test_files` counts them (or source-blocked ones). `--server` rejects `--fix`, `--jobs`, `--json`.

### lint | - | §5.6 | pionc lint
41 mandatory `L_*` rules + opt-in diagnostic-only `--rule L_DEBUG_ASSERT_IN_TEST` (no `"machine"` edit). `--fix` applies `"machine"` edits (e.g. `L_MAP_KEYS_LENGTH`). `--fix --wrap-unsafe` only wraps unguarded ops in unsafe blocks and lists remaining errors. See `docs/diagnostics.md`.

### audit | unsafe,trust | §5.6.1 | pionc audit
Unsafe ops/trust boundaries per pkg/file (`--json`: counts, locs). Expands with `--workspace`, `--include-tests`, `--include-deps`. `tests_skipped` lists pkgs blocked by source errors.

### query | - | §5.2 | pionc query
`--package`: `query types` only; `--include-tests`: `query types`/`analyze` only.

### emit-sig | - | - | pionc emit-sig

### provenance | - | §6.2 | pionc provenance
Prints embedded manifest incl `-D` values; omit secrets or pass `--no-provenance`.

### tree-hash | - | §6.2 | pionc tree-hash
Prints package input digest.

### build | cross,cross-compile,zig,musl,glibc,strip | §6.1 | pionc build
`--release` strips `debug_assert`. Cross: `--target amd64_sysv-gnu.2.28`, `arm64-musl` (static), `x86_64-windows-gnu`; auto-picks Zig (`PATH`/`PION_ZIG`) or cross GCC. `--target arm64_apple,amd64_sysv-musl,amd64_win --out-dir dist [--json]` -> `dist/<name>-<target>`. `--strip` drops symbols (Zig/llvm-mingw PE lacks them). `CC="zig cc"`/`CC="ccache gcc"` word-split. `E_CROSS_C_SOURCE`/`E_CROSS_LINK` list pkg & required target sysroot `[link.<os>] libs`. Cache only Zig in CI (inode-keyed global cache misses). Repeatable `-D KEY=VALUE` (also `run`/`test`) feeds `build_define("KEY")`.

### run | - | §5.10 | pionc run

### diag | deps,ldd,otool,imports,glibc | §6.1 | pionc diag
`deps`: dynamic deps (ELF `NEEDED`+max `GLIBC_x.y`, Mach-O dylibs, PE DLLs); gates `--allow-system`, `--allow <lib,...>`, `--max-glibc 2.28`, `--max-macos 11.0`, `--static` (missing fields fail). `wasm-size`: Wasm32 code/dominator/what-if bytes. `native-size`: ELF64/Mach-O64/PE32+ sections, per-pkg `.text` (std C glue `<pkg> (native)`), direct `init_consts`/`init_chunk_*` bytes (nontransitive), canon-hash `--diff`.

### profile | - | §5.9 | pionc profile

### bench | - | §5.8 | pionc bench
`--save`/`--compare` (±3% noise). Repeatable literal-OR `--filter` (not regex); 0 hits fail unless `--allow-empty`. Skips `*_test.pion`; use `*_bench.pion` (0 B in `build`/`run`/`test`).

### fmt | - | - | pionc fmt

### test | - | §5.3 | pionc test
Repeatable literal-OR `--filter`; 0 hits fail unless `--allow-empty`, `--no-run`, or `--affected-from`. `--workspace` (`test`/`check`/`lint`): all members; `unlisted_projects` lists uncovered tracked ones.
`--events <file>`: NDJSON (`run_start`, `unit_start`, `unit_done`, `summary`) beside text/`--json` (match `unit` for unfinished batches; no `-`/`--no-run`). `--report <file>`: marked `--json` beside text.
`--affected-from X --write-reach X` (repeatable `--affected-from` each vouches alone; `--always-filter <s>` adds hits; omit `--filter`). Exit 4: `--write-reach` failed (`reach_snapshot`); 5: `--report` failed; 1: other.
Pure passes (no IO/clock/threads/mut globals/`extern "C"` in reach) cache in `testres/` (`ok`, no link/run); `--no-test-cache` / `PION_NO_TEST_CACHE=1` runs all.
`--no-run [-o <out>]` builds only (`--json`: paths, ordered names, source files; no `--isolate`); `[link]` libs/objects/flags relink. `[test] build_bin = true` builds exe first, sets `PION_TEST_BIN` (`std/cmdtest`).
`--profile[=alloc,rc|alloc|rc|all]` links `libpionrt_prof.a` for `os::budget_counters`/`os::check_budget` (no profile file).

### doc | - | §5.4 | pionc doc

### docs | - | §5.11 | pionc docs

### extract-lean | - | §5.5 | pionc extract-lean

### init | - | - | pionc init

### fetch | - | §6 | pionc fetch

### add | - | §6 | pionc add

### install | go_install,cargo_install | §6.1 | pionc install
Installs release exe to `<prefix>/bin` (`--root`/`$PION_INSTALL_ROOT`, default `~/.pion`): `./tool`, `https://host/repo.git --tag v1 --subdir tools/x`, or `<registry-name>`. Unchanged skips reinstall.

### remove | - | §6 | pionc remove

### update | - | §6 | pionc update

### search | - | §6 | pionc search
Check registry before writing parsers/codecs.

### doctor | - | §6.1 | pionc doctor
`--target <t>[,<t>...] [<project>]`: C toolchain readiness, driver/version, link/runtime flags; with project, lists sysroot libs/`c_sources` inputs.

### cache | - | §6 | pionc cache
CAS: `$PION_CACHE_DIR`. Deps: `$PION_DEP_CACHE_DIR` or `$PION_GIT_CACHE_DIR`/`$PION_REGISTRY_CACHE_DIR`. Remote CAS: `$PION_REMOTE_CAS_URL` (`*_TOKEN`, `*_READONLY=1`, `*_TIMEOUT_MS`; off on `--offline`).
CI: `KEY=$(pionc cache key --slot linux --locks pion.lock)`, restore via `cache key --json` -> `restore_prefix`. Save after `pionc cache pack-ci --locks pion.lock [--drop-testbin] [--drop-testmeta] [--drop-testres] [--drop-reachfp] [--drop-cstub] [--drop-bin] [--used-since <restore time>] [--max-mb N]`.

### clean | - | §6 | pionc clean

### version | - | - | pionc --version

### help | - | §5 | pionc --help
`pionc <cmd> --help|-h` prints usage (`pionc query types -h --json` -> `{"ok":true,"usage":"..."}`). Flags after `run` input or `--` go to program.

## world — `World`, `#no_io`, threads, Wasm plugins

### World | capability,io,main,fs,files,env,args | §1 | `World` capability
Explicit `World`: `pub fn main(world : World) -> Int { io_println(world, "hi"); 0 }`. Missing: `E_CAPABILITY_MISSING` (edit adds `world : World`). Keep domain pure. `fs_read(world, p) -> Result[String, String]`, `env_get(world, k) -> Option[String]`.

### os-primitives | clock_monotonic_us,fs_mmap_ro,fs_write_atomic_bytes,monotonic,mmap | §3.1 | No-`World` OS primitives
Also under `--emit-staticlib --no-main`: `clock_monotonic_us() -> Int64`, `fs_mmap_ro(path : String) -> Result[Bytes, String]` (RO mmap, mutation traps), `fs_write_atomic_bytes(path : String, data : Bytes) -> Result[Unit, String]` (temp + `fsync` + atomic `rename`).

### unsafe | ffi,pointer,forbid_unsafe | §1 | Unsafe operations
`unsafe { ... }` wraps raw ptr ops or checked foreign calls; `unsafe fn` shifts preconditions to callers.
`[unsafe] check = "warn"` or `"deny"` in `pion.toml`; `#![forbid_unsafe]` bans in file.

### #no_io | no_io,render_thread | §1 | `#no_io` / `#render_thread`
No `World`/IO/`scope` (`E_NO_IO_VIOLATION`); use `Channel` to worker. `#![no_io]`/`#![render_thread]` or `[no_io] enabled = true` (alias `[render_thread]`; prod only, excludes `*_test.pion`).

### scope | spawn,threads,concurrency | §3.3 | `scope` / `spawn`
`scope(world, fn(s : Scope) -> Unit { spawn(s, fn() -> Unit { let _ = ch.send(1) }) })` joins OS threads. Captures `Send`; sync via `Channel`/`Mutex`/`AtomicInt` (never `sleep_ms`). Storing/returning/capturing `s` is `E_SCOPE_ESCAPE` (nested `scope` may use outer).

### wasm-plugin | wasm,wasm32,wasm_import | §4.4 | Wasm32 plugins
`--target wasm32 --wasm-plugin`: no JS glue; exports `memory`, `extern "C" fn`, `pion_plugin_alloc`/`pion_plugin_free`; imports `#wasm_import("host", "f")`.

### ffi | extern,c,ptr | §4.2 | C FFI
`extern "C" fn f(p : Int) -> Int = "c_sym"`; `Ptr`, `ptr_alloc`, `cstr_to_str`; `-l <lib>`. Raw `Float`: `ptr_read_float(p, off) -> Float`/`ptr_write_float(p, off, v : Float)` (32-bit FP; `ptr_read_f32`/`ptr_write_f32` use `Double`).

### world-builtins | - | §4.2 | `World` built-in signatures
io_print(world, s : String) -> Unit | Stdout, no newline.
io_println(world, s : String) -> Unit | Stdout + newline.
io_eprintln(world, s : String) -> Unit | Stderr + newline.
io_read_line(world) -> Option[String] | Stdin line minus `\n`/`\r\n`; `None` at EOF.
fs_read(world, path : String) -> Result[String, String] | UTF-8 file.
fs_read_if_exists(world, path : String) -> Result[Option[String], String] | Regular files; `Ok(None)` only if missing.
fs_write(world, path : String, content : String) -> Result[Unit, String] | Create/truncate.
fs_read_bytes(world, path : String) -> Result[Bytes, String] | File bytes.
fs_read_bytes_if_exists(world, path : String) -> Result[Option[Bytes], String] | Regular files; `Ok(None)` only if missing.
fs_write_bytes(world, path : String, data : Bytes) -> Result[Unit, String] | Create/truncate.
fs_append(world, path : String, content : String) -> Result[Unit, String] | Append (create if missing).
fs_mtime_ms(world, path : String) -> Int64 | mtime ms (follows links); error/missing `-1`.
fs_exists(world, path : String) -> Bool | Exists (follows links); dangling link/err `false` (`std/fs` `try_exists`).
fs_is_dir(world, path : String) -> Bool | True if dir.
fs_mkdir_p(world, path : String) -> Bool | mkdir -p (`std/fs` `create_dir_all` reports err).
fs_list_dir(world, path : String) -> Array[String] | Sorted names; empty on err (`std/fs` `read_dir`).
fs_remove(world, path : String) -> Bool | Unlink file; dirs stay `false` (`std/fs` `remove_dir`/`remove_all`).
fs_remove_if_exists(world, path : String) -> Result[Bool, String] | `Ok(false)` only if missing; dir errors.
fs_rename(world, from : String, to : String) -> Bool | Rename (`std/fs` `rename` reports kind).
fs_size(world, path : String) -> Int64 | Bytes (follows links); error/missing `-1`.
fs_lstat(world, path : String) -> Result[String, String] | `"<kind>|<size>|<exec01>|<mtime_ms>|<dev>"` (`file`/`dir`/`link`/`other`, nofollow).
fs_readlink(world, path : String) -> Result[String, String] | Symlink target (Win: resolved path).
fs_symlink(world, target : String, linkpath : String) -> Bool | Symlink; always `false` on Win (`std/fs` `symlink`).
fs_chmod(world, path : String, mode : Int) -> Bool | Mode; Win: only RO via `0o200` (`std/fs` `set_permissions`).
fs_read_range_nofollow(world, path : String, offset : Int64, length : Int, expected_size : Int64) -> Result[Bytes, String] | Nofollow range; `Err("changed")` if changed.
clock_now_ms(world) -> Int64 | Wall-clock ms since the Unix epoch.
proc_exec(world, argv : Array[String]) -> Int | Run `argv` on caller stdio; exit code.
proc_exec_capture(world, argv : Array[String]) -> Result[String, String] | Exit 0: `Ok(stdout)`, else `Err("exit <code>: <stdout>")`.
proc_exec_capture_bytes(world, argv : Array[String]) -> Result[Bytes, String] | Exit 0: `Ok(stdout)` bytes, else `Err("exit <code>")`; drops child stderr.
env_get(world, name : String) -> Option[String] | Env var.
args_get(world) -> Array[String] | Argv, prog first (same as `world_args`).
world_args(world) -> Array[String] | Argv, prog first.
world_argc(world) -> Int | Arg count incl prog.
world_argv(world, i : Int) -> String | Arg `i` (`0` is program name).

## std — Standard library packages (`pionc docs fs::read_file`, `pionc docs tls::tls_last_io_error`, `pionc docs fetch::cause_kind`)
