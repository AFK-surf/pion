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
  - world: the `World`-gated builtin list is read from `is_world_builtin`; the
    `world-builtins` entry gives every builtin's signature and one line, checked
    against that list and the return types of `check_world_builtin_call`, and
    becomes one entry per builtin;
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
Parameter and return types are explicit.
  pub fn area(w~ : Int, h~ : Int = 1, scale? : Int) -> Int { w * h }
- `w~` labeled (`f(w=3)`), `p : T = d` default, `opt? : T` is `Option[T]` inside.
- Methods `fn Type::m(self : Type) -> R` called `v.m()`; statics `Type::new(...)`. `pub` exports (`alias::f`).

### let | let_mut,mut,assignment,const | §3.3 | Bindings and assignment
`let x = 1`, `let mut n : Int = 0`, `n += 1`, `let (a, _) = t`, `t.0`; top-level `let` constants.

### literals | int,int64,string,char,byte,raw_string | §3.1 | Literals and strings
`42` Int (32-bit), `42L` Int64, `42U` UInt, `3.14` Double, `1.5f` Float, `b'a'` Byte, `'a'` Char; UTF-8 strings with interpolation `"x=\{e}"`; raw lines start with `#|`.

### control_flow | if,while,for,loop,break,continue,guard | §3.3 | if / while / for / guard
`if c { a } else { b }` is an expression; `for i in 0..n` (`0..=n` closed), `for i, x in arr`, `while c { }`, `guard n > 0 else { return 0 }`. No tuple pattern in `for`: `for p in pairs { let (a, b) = p }`.

### match | pattern,patterns,is,exhaustive | §3.3 | match, patterns, `is`
`match v { Some(s) if s != "" => 1, _ => 0 }` must be exhaustive (`E_NON_EXHAUSTIVE`); `if v is Some(x) { }` binds.

### ? | try,question_mark,error_propagation | §3.3 | Postfix `?`
`r?`: `Result[T, E]` in a fn returning `Result[_, E2]` (single-hop `#into` converts `E`), `Option[T]` in one returning `Option[_]`. Discarded `Result`: `E_UNHANDLED_RESULT` (use `let _ = r`).

### closures | closure,lambda,fn_value | §3.3 | Closures and function values
`fn(x : Int) -> Int { x + 1 }`; type `(Int) -> Int`; captures immutable bindings by value.

### mut_params | mut,inout,mut_self | §3.4 | `mut` (in-out) parameters
  fn bump(mut c : Counter, by : Int) -> Unit { c.n = c.n + by }
  bump(mut c, 2) // place rooted at `let mut`: x, x.f, a[i]
Written fields must be `mut`. Overlapping places in a call: `E_VERIFY_ALIASING`. `mut self` methods are called `recv.m()`.

### move_params | move,transfer | §3.4 | `move` parameters
  fn commit(m : Mutex[Array[Int]], move v : Array[Int]) -> Unit { m.set(move v) }
Callers pass a `Send`, fresh or `move x` value (else `E_NOT_SEND`); the body owns it. No `mut`/`into`/default/`self`; not a function value or `dyn`-safe.

### #into | into,conversion | §3.4 | `into` parameters and `#into` converters
`#into pub fn M::from_int(v : Int) -> M` lets `fn walk(into d : M)` accept `walk(5)`; single hop.
Generic targets bind from the converter's result: `fn f[K : Eq](into k : Live[K])` takes `f("a")` (`K = String`).
A leading-dot argument not a variant of the target reaches the one converter source that has it: `into a : Live[Align]` takes `.Center`.

### .Variant | leading_dot,dot_variant | §3.3 | Leading-dot variants
With a known expected enum/`Option`/`Result` type: `let c : Color = .Red`, `draw(mode=.Fill)`, patterns `.Red =>`.

### import | imports,package,pion.toml | §6 | Packages and imports
`import "json"` then `json::parse(...)`; `import "x" as y`; deps in `pion.toml` (`pionc add`).
Standard library (`os`, `proc`, `json`, `http`, `tls`, ...) ships with pionc: `os = { std = true }` (`pionc add --std os`), no git rev, works `--offline`.

### pub_use | use,reexport,re-export,facade | §3.2 | `pub use` re-exports
`import "a"` then `pub use a::Foo` / `pub use a::Foo as Bar`. Downstream `b::Bar` is `a::Foo` (same type, no wrapper, no need to `import "a"`). One explicit `pub` symbol per line, no `*` or bare `use`.

### embed | include_str,include_bytes,pkg_version,build_define,go_embed,ldflags,version | §3.3 | Compile-time files and build info
Whole top-level `let` initializer only (`E_EMBED_CONTEXT`): `let HELP : String = include_str("help.txt")`, `let LOGO : ImmBytes = include_bytes("logo.png")` (literal paths relative to source, inside package), `let VERSION : String = pkg_version()` (calling package's `[package] version`, so read in the executable and pass to libraries), `let SHA : Option[String] = build_define("GIT_SHA")` (`pionc build|run|test -D GIT_SHA=$(git rev-parse HEAD)`).
- Static immortal data resolved after type checking, usable anywhere. Package cache keys include contents, version and `-D` values read. User definitions shadow builtins.

### test | tests,assert,debug_assert,bench,bench_loop | §3.2 | `test` and `bench` blocks
`pionc test` runs `test "t" { assert(f() == 3, "f") }`: non-keyword `assert(cond[, msg])` (shadowable, lazy `msg`) stays active in `--release`, while `debug_assert` is stripped. `test "io" (w : World) { ... }` gets the test binary's `World` for IO (other params: `E_TEST_PARAMS`). `pionc bench` runs `bench "b" { bench_loop { f() } }`.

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
Static methods (no `self`): `trait FromArg { fn parse_arg(s : String) -> Option[Self] }`. Call by path via bound (`[T : FromArg]`) or impl target. Neither values (wrap in closure) nor `dyn`-safe.
Impls repeat trait labels and `opt?` (`fn fmt(self : Self, width~ : Int, pre? : String)`). All trait calls take named args. Omitted `opt?` is `None`. No default arguments on trait methods (`E_TRAIT_METHOD_SIGNATURE`): use `opt?` and `unwrap_or`.

### derive | json,show,fromtree,serialize,deserialize,debug,#json | §3.2 | `#derive(Json, Show, FromTree)`
  import "json"   // json = { std = true }; Show: "fmt"
  #derive(Json, Show)
  pub struct Conf { #json(rename = "listen-addr") addr : String  #json(default = 8080) port : Int  verbose : Option[Bool] }
`json::to_string(c)` / `let c : Conf = json::from_str(text)?` (`$.port: expected integer (Int), found string`), `fmt::show(c)`. Field `rename`, `default = <expr>`, `skip`, `omit_default`; type also `rename_all`, `tag`, `content`. Enums: `"Empty"`, `{"Circle":1.5}`, `{"Rect":[1.0,2.0]}`. Generic: `v.to_json_string()` / `T::from_json_str(text)` / `v.show_string()`; arrays `json::array_to_string` / `array_from_str`.
`FromTree`: `T::read_tree(Some(node), prev)` (`json::TreeNode`), reuses `prev`.

### dyn | dyn_trait | §3.2 | `dyn Trait`
Trait objects; `x as dyn T`; object-safe traits only; `!Send`.

### Send | send,not_send | §1 | Send
`!Send`: structs with `mut` fields, `Array`, `FixedArray`, `Map`, `Bytes`, `dyn Trait`, `Strong`/`Weak`/`Scope` (not even with `move`); everything else immutable is `Send` (`Mutex[T]`, `Channel`, `AtomicInt` too). Capturing `!Send` in `spawn` is `E_NOT_SEND`: use `Mutex::new`, `AtomicInt` or `move`.

## verify — `#verify` and Lean 4 extraction

### #verify | verify,verify_opaque,formal | §3.4 | `#verify` functions
`#verify pub fn f(x : Int) -> Int { x + 1 }`; also methods, `#verify impl`, `#![verify]` (file); `#verify_opaque` opts out (a Lean axiom).

### allowed | subset,supported | §3.5 | Allowed in `#verify`
`mut` params, loops, recursion, structs/enums/traits/generics, integers, `String`, `Option`/`Result`, containers, tuples; `Double` only as bits (`Double::from_bits`, `to_bits`).

### forbidden | unsupported,float,closures,world | §3.4 | Banned in `#verify`
`E_VERIFY_UNSUPPORTED`: `World`, `Ptr`, `Scope`, `Channel`, `Mutex`, `AtomicInt`, `Strong`, `Weak`, `Float`, `dyn Trait`; `Double` literals/arithmetic/comparison; `physical_equal`, `black_box`. Unmarked callees: `E_VERIFY_UNVERIFIED_CALLEE`. Closures capture only immutable Copy values (`E_VERIFY_CLOSURE_CAPTURE`). Prefer data in/out over callbacks, `Int64` ms over `Double` time.

### ownership | move,borrow,unique | §3.4 | Moves and borrows of Unique values
Containers and `mut`-field structs are Unique: no use after move (`E_VERIFY_MOVE`); non-`mut` params are read-only, `.copy()` them (`E_VERIFY_BORROW_ESCAPE`, `E_VERIFY_MUT_ESCAPE`).

### extract-lean | extract,lean4,aeneas | §3.5 | Lean 4 extraction
`pionc extract-lean --out lean_out .` writes Lean 4 over `Aeneas.Std` + `PionLean`. Not extractable (`E_EXTRACT_UNSUPPORTED`): closures, interpolation, `as`, unmodelled builtins (`Array::sort`), `Byte`/`Int8` shifts. Gate: `sh scripts/test-lean.sh <pionc>`.

## builtins — Built-in type methods

### Int | Int64,UInt,UInt64,Int8,Byte,Char | §3.3 | Integer, Byte, Char methods
Explicit conversions (`to_int64()`, `to_double()`); `to_string(radix=16)`; `Int::unsafe_to_char()`. `Bool::to_int()` / `to_uint64()` never jump.

### Double | Float,math | §3.3 | Double / Float methods
`to_int()` saturates (NaN -> 0); `Double::from_bits(Int64)` / `to_bits()` are `#verify`-safe.

### String | str | §4.2 | String (UTF-8, immutable)
`length()` counts bytes; `index_of(s)` is -1 if absent; `to_int() -> Option[Int]`.

### StringBuilder | sb,builder | §4.2 | StringBuilder
`StringBuilder()`, `StringBuilder::with_capacity(n)`.

### Array | vec,list | §4.2 | Array[T]
`[1, 2]`, `Array::new()`, `Array::make(n, v)`; `pop() -> Option[T]`, `remove(i) -> T`, `insert(i, v)`, `index_of(v) -> Option[Int]`. `sort()` (`Int`/`Int64`/`String`; integers: introsort, worst `O(n log n)`) is not `#verify`-able.

### FixedArray | fixed_array | §3.3 | FixedArray[T]
`FixedArray::make(n, v)`, `FixedArray::makei(n, f)`, `FixedArray::from_array(a)`.

### ImmArray | immutable_array | §3.3 | ImmArray[T]
Immutable, `Send`: `ImmArray::from_array(a)` or `a.to_imm()`.

### Map | hashmap,dict | §3.3 | Map[K, V]
`Map([("a", 1)])`, `Map::new()`; `get(k) -> Option[V]`.

### Bytes | StrView,BytesView | §4.2 | Bytes and views
`Bytes::new(len)`, zero-copy views. On `Bytes` alone, `write_*(off: Int, v: T) -> Unit` mirrors `read_*(off) -> T`. Bounds trap before mmap protection.

### Channel | chan | §3.3 | Channel[T]
`Channel::new(cap)`, `send(v) -> Bool`, `try_send(v) -> Result[Bool, Unit]` (Ok(true) sent, Ok(false) closed, Err(()) full), `recv() -> Option[T]` (None when closed and drained), `try_recv() -> Result[Option[T], Unit]`. `try_drain(dst, max) -> Result[Int, Unit]` moves up to `max` buffered values to `dst` under one lock (empty: `Ok(0)` open, `Err(())` closed). `try_send(move x)` consumes and drops `x` even on `Err(())` or `Ok(false)`.

### Mutex | lock | §3.3 | Mutex[T]
`Mutex::new(v)`; `with_lock(fn(v) { ... })` (result must not reach `v`), `update(fn(v) { ... })`, `replace(new_v) -> T` (swap, return the old value), `replace_with(fn(v) { (new_v, r) }) -> R` (swap, return `r`; `r` may be `v`), or `lock()` / `set(v)` / `unlock()` / `unlock(v)` (store + release); a struct with `mut` fields of `Send` or shareable-container type can be guarded.

### Strong | rc,owner,handle | §3.3 | Strong[T]
Single-threaded, no IO. `let s = Strong::new(node)`, `get() -> T`, `downgrade() -> Weak[T]`. Last owner drop immediately invalidates weak handles.

### Weak | weak_ref,weakref,cycle,parent | §3.3 | Weak[T]
Non-owning parent/callback link. `upgrade() -> Option[T]`, `is_alive() -> Bool`, `Weak::empty() as Weak[T]` (dead).
  let me = s.downgrade()
  node.on_tick = fn() { match me.upgrade() { Some(n) => n.tick(), None => () } }

### AtomicInt | atomic | §3.3 | AtomicInt
`AtomicInt::new(v)`; `fetch_add(d)` returns the old value.

### Option | some,none | §3.3 | Option[T]
`Some(v)` / `None`; use `match`, `is`, `?` or `unwrap_or(d)` (no `unwrap()`).

### Result | ok,err | §3.3 | Result[T, E]
`Ok(v)` / `Err(e)`; `?` propagates; `unwrap_or(d)`.

### simd_f32 | simd,simd_lerp_f32,simd_add_scaled_sum_f32,simd_floor_sum_update_f32,lerp | §4.2 | Batch `Float` SIMD over `Ptr`
`simd_lerp_f32(dst,a,b,w,n)`: `(a+a*-w)+b*w`, `simd_add_scaled_sum_f32(dst,base,l,r,k,n)`: `base+(l+r)*k`. `simd_floor_sum_update_f32(dst,base,l,r,bias,k,subtract,n)`: `base +/- floor(((l+r)+bias)*k)` (skip zero bias).
Use `fixed_array_data_ptr(a)`, n floats (negative traps). IEEE, no FMA, NaN `0x7fc00000`. In-place allowed; partial overlap runs forward.

### simd_crc32 | simd,crc32,crc32c,simd_crc32_ieee_bytes,simd_crc32_ieee_imm_bytes,simd_crc32c_bytes,simd_crc32c_imm_bytes | §4.2 | CRC-32 (IEEE, Castagnoli)
`simd_crc32_ieee_bytes` (`0xEDB88320U`) and `simd_crc32c_bytes` (`0x82F63B78U`) update a UInt over `[start,end)`. Start at `0U`, chain. `_imm_bytes` takes ImmBytes.

### simd_find | simd,simd_find_byte_bytes,simd_find_byte_str,simd_find_any2_bytes,simd_find_any2_str,simd_find_any3_bytes,simd_find_any3_str,simd_find_any4_bytes,simd_find_any4_str,simd_find_ascii_special2_bytes,simd_find_ascii_special2_str,simd_find_bytes,simd_find_str,simd_mismatch_bytes,simd_cmp_bytes,simd_count_chars_bytes,simd_find_range_bytes,simd_count_ones_u64,memchr,memmem,memcmp,find | §4.2 | SIMD byte search, compare
`simd_find_*_{bytes,str}(data, start, end, ...)`: first in `[start,end)` or -1. `byte`, `any2/3/4`: any given byte, `ascii_special2` also <32 or >=128. `simd_find_{bytes,str}(..., needle)`: substring, empty at start.
`simd_mismatch_bytes(a, a0, a1, b, b0, b1)`: common prefix; `simd_cmp_bytes`: unsigned order -1/0/1; `simd_find_range_bytes`: find `b` in `a`; `simd_count_chars_bytes(a, a0, a1)`: UTF-8 chars. Any bytes, String or view. `simd_count_ones_u64(w, a, b)`: set bits.
Bad ranges panic. `_bytes` takes ImmBytes.


## errors — Diagnostic codes (examples: docs/diagnostics.md)

### E_AMBIGUOUS_INTO | - | §3.4 | Several `#into` converters match; remove one
### E_INVALID_INTO | - | §3.4 | `#into` must be `Target::from_x(v : Src)` or `Src::to_x(self : Src)` on a local type
### E_BENCH_LOOP_CONTEXT | - | §3.2 | `bench_loop` must be a direct statement of a `bench`
### E_BENCH_LOOP_DUPLICATE | - | §3.2 | Only one `bench_loop` per `bench`
### E_BENCH_LOOP_CONTROL_FLOW | - | §3.2 | return/break/continue may not leave `bench_loop`
### E_CACHE_FP | - | §6 | Existing `qbe`, `libpionrt.a` or `libpionrt_simd.a` unreadable. Fix permissions
### E_DEV_DEPENDENCY_IMPORT | - | §6 | Dev-dependency imported outside `*_test.pion`
### E_TEST_BUILD_BIN_NO_MAIN | - | §5.3 | `[test] build_bin = true` on a package without `fn main`
### E_DUPLICATE_C_SYMBOL | - | §6 | Two packages export the same `extern "C"` symbol
### E_DUPLICATE_PACKAGE | - | §6 | Package name used twice in a workspace
### E_DUP_DEF | duplicate | §6 | Duplicate definition. Rename one
### E_IMPORT_CYCLE | - | §6 | Cyclic package dependency; split out shared code
### E_UNKNOWN_PACKAGE | - | §6 | Package not declared in `pion.toml` (`pionc add`)
### E_INTERNAL_STUB | - | §6 | `.pionstub` round-trip failure under `PION_STRICT_STUB=1` (compiler bug)
### E_INTERNAL_STUB_LOC | - | §6 | Upstream `.pionstub` lacks `/*@loc*/` for a node codegen needs (compiler bug)
### E_EMBED_ARG | - | §3.3 | Compile-time builtin expects a string literal, define key `[A-Za-z_][A-Za-z0-9_]*` or no argument (`pkg_version()`)
### E_EMBED_CONTEXT | - | §3.3 | Compile-time call must fill a top-level `let` initializer. Use `let NAME : T = include_str("...")` then `NAME`
### E_EMBED_ESCAPE | - | §3.3 | Use package-local relative paths. Absolute paths and escapes via `..` or symlink fail
### E_EMBED_INTERNAL | - | §3.3 | Compile-time requests differ from those recorded for the same package sources (compiler bug)
### E_EMBED_INVALID_UTF8 | - | §3.3 | `include_str` file is not UTF-8; use `include_bytes`
### E_EMBED_NOT_FILE | - | §3.3 | Embed requires a regular file (directories fail)
### E_EMBED_NOT_FOUND | - | §3.3 | Missing embedded file (source-relative path)
### E_EMBED_NO_VERSION | - | §3.3 | `pkg_version()` outside a package with a `pion.toml`
### E_EMBED_PATH | - | §3.3 | Embedded path is empty, holds NUL or uses `\`; write it with `/`
### E_EMBED_TOO_LARGE | - | §3.3 | File exceeds 16 MiB (`include_str`) or 256 MiB (`include_bytes`), including growth during reads. Load at runtime
### E_INVALID_ARGS | - | §5 | Bad command-line arguments (see `pionc --help`)
### E_INTERNAL_ARTIFACT_INPUT | - | §5 | Internal CAS `.pionstub` / `.pionsig` as source. Pass `.pion` files or a package directory
### E_INVALID_MANIFEST | - | §6 | Unreadable or invalid `pion.toml`
### E_REGISTRY_DISABLED | - | §6 | `$PION_REGISTRY=off` and no `--registry`/`--path`/`--git`
### E_REGISTRY_UNREACHABLE | - | §6 | Registry fetch failed or no offline mirror
### E_REGISTRY_INVALID_CATALOG | - | §6 | Malformed registry `catalog.json`
### E_STD_NOT_FOUND | - | §6 | `{ std = true }` but no standard library next to pionc; reinstall or set `PION_SRC`
### E_STD_UNKNOWN_PACKAGE | - | §6 | Unknown std package (error lists available ones)
### E_MAP_KEY_TYPE | - | §3.3 | Map key must be `String`, a scalar, a unit enum or a small scalar tuple/struct
### E_PARSE | syntax_error | §3.1 | Syntax error (check braces, `[T]` generics, foreign syntax)
### E_PRIVATE_FIELD | - | §3.2 | `priv` field used from another package
### E_CROSS_NO_TOOLCHAIN | - | §6.1 | Missing cross/libc-variant C compiler. Run `pionc doctor --target <t>`. Install Zig (or set `PION_ZIG`) or distro cross GCC, or set `CC`

### E_MACOS_MINOS_MISMATCH | - | §6.1 | Runtime requires newer macOS than MACOSX_DEPLOYMENT_TARGET
### E_CROSS_RUNTIME_BUILD | - | §6.1 | Cross runtime build failed. Run `pionc doctor --target <t>` for C errors. For archive errors set `AR` to a target archiver path (Apple `/usr/bin/ar`, ELF `zig`)

### E_CROSS_C_SOURCE | - | §6.1 | Cross/libc-variant package `c_sources` build failed (see above). Add non-libc headers via target `--sysroot` or `CC`. `pionc doctor --target <t> <project>` lists native inputs

### E_CROSS_LINK | - | §6.1 | Cross/libc-variant link failed. Listed packages need `[link.<os>] libs` in target sysroot (Zig bundles only libc)

### E_DOCTOR_PROJECT | - | §6.1 | `pionc doctor --target <t> <project>`: missing `pion.toml` or project load failure

### E_TARGET_LIBC_NEEDS_ZIG | - | §6.1 | `-gnu.X.Y` needs Zig as `CC`. Set `CC=zig` or unset `CC`/`CXX` for auto-selection

### E_TARGET_UNKNOWN | - | §6.1 | Unknown `pionc build --target a,b` / `doctor --target` spec. Use a name, `<linux>-gnu.X.Y`, `<linux>-musl` or triple alias

### E_BUILD_TARGET_DUPLICATE | - | §6.1 | Duplicate target in multi-target `pionc build`

### E_BUILD_OUT_DIR | - | §6.1 | Cannot create multi-target `pionc build --out-dir`. Use a writable dir

### E_DIAG_DEPS_GATE | - | §6.1 | `pionc diag deps` failed. `violations[]`: `not_allowed`, `glibc_too_new`, `macos_too_new`, `not_static`, `not_applicable` (format lacks `--max-glibc` / `--max-macos` data). Lower glibc floor (`--target <t>-gnu.X.Y`), rebuild with `-musl` or widen `--allow`

### E_DIAG_NATIVE_FORMAT | - | §6.1 | `pionc diag native-size`: unreadable or unsupported executable. Check path

### E_DIAG_NATIVE_NO_SYMBOLS | - | §6.1 | `pionc diag native-size`: stripped ELF/Mach-O lacks symbols. Omit `--strip` or use symbol-free `--max-bytes`. Zig-linked PE gives sections only (`"analysis":"partial"`)

### E_DIAG_NATIVE_USAGE | - | §6.1 | Bad `pionc diag native-size` arguments

### E_DIAG_SIZE_BUDGET | - | §6.1 | `pionc diag native-size --max-bytes N`: executable exceeds N bytes. Use `--release`, `--strip`, drop dependencies or raise budget

### E_DIAG_DEPS_FORMAT | - | §6.1 | `pionc diag deps` needs a readable ELF64/Mach-O 64/PE executable

### E_DIAG_DEPS_USAGE | - | §6.1 | Bad `pionc diag deps` arguments (`--max-glibc` takes X.Y[.Z])

### E_INSTALL_USAGE | - | §6.1 | Bad `pionc install` arguments (one source; refs and `--subdir` only with git)

### E_INSTALL_SOURCE | - | §6.1 | `pionc install` source unresolved (missing `pion.toml`, unknown registry package, failed git fetch, `--offline` cache miss)

### E_INSTALL_BUILD | - | §6.1 | Package release build failed (see diagnostics above)

### E_INSTALL_WRITE | - | §6.1 | Cannot write `<prefix>/bin`. Check `--root` / `PION_INSTALL_ROOT` permissions

### E_PROFILE_STRIPPED | - | §5.9 | `--profile` with a strip flag (`-s`, `-S`, `-x`, `--strip-all`, `-Wl,-x`, also via `PION_LDFLAGS`); remove it
### E_PROFILE_UNSUPPORTED_TARGET | - | §5.9 | No profiling on Windows targets (nor counters on `wasm32`)
### E_PROFILE_RT_CONFLICT | - | §5.9 | `PION_RT_LIB` set without `PION_RT_PROF_LIB` under `--profile`
### E_PROFILE_RT_MISSING | - | §5.9 | `libpionrt_prof.a` not found; reinstall
### E_TEMP_DATA_PTR | - | §4.2 | Temporary passed to `*_data_ptr`; bind it to a local
### E_TRAIT_METHOD_MISSING | - | §3.2 | `impl` lacks a trait method
### E_UNKNOWN_TRAIT | - | §3.2 | Unknown or unimported trait
### E_UNKNOWN_VARIANT | - | §3.2 | Enum has no such variant
### E_USE_AFTER_MOVE | moved | §1 | Value used after `move`; copy it first
### E_DOCS_NOT_FOUND | - | §5.11 | `pionc docs` found nothing; try `pionc docs search <word>`
### E_WASM_IMPORT_CONFLICT | - | §4.4 | Conflicting `#wasm_import` bindings for one symbol
### E_EXTRACT_UNSUPPORTED | - | §3.5 | Not extractable to Lean (closures, interpolation, `as`, unmodelled builtins)

## cli — `pionc` commands

### check | - | §5.1 | pionc check
`--json`: `code`, `fixit`, `edits`. `--fix` applies `"machine"`, leaves `"maybe"` in output. `--include-tests` checks `*_test.pion` as `pionc test` does (with `[dev-dependencies]`), else `unchecked_test_files` counts them (with it: those behind source errors). `--server` rejects `--fix`, `--jobs` and `--json`.

### lint | - | §5.6 | pionc lint
20 mandatory `L_*` rules plus diagnostic-only opt-in `--rule L_DEBUG_ASSERT_IN_TEST` (no `"machine"` edit). `--fix` applies `"machine"` edits from mandatory rules (e.g. `L_MAP_KEYS_LENGTH`). `--fix --wrap-unsafe` applies no other edit: it wraps unguarded operations in lexical unsafe blocks and lists the errors left. See `docs/diagnostics.md`.

### audit | unsafe,trust | §5.6.1 | pionc audit
Reports unsafe operations and trust boundaries per package and file. `--json`: counts and locations. `--workspace`, `--include-tests` and `--include-deps` expand it. `tests_skipped` names packages whose tests were left out behind source errors: fix them, audit again.

### query | - | §5.2 | pionc query
`--package` is `query types` only; `--include-tests` is `query types`/`analyze` only.

### emit-sig | - | - | pionc emit-sig

### provenance | - | §6.2 | pionc provenance
Print the embedded build manifest, `-D` values included: keep secrets out or use `--no-provenance`.

### tree-hash | - | §6.2 | pionc tree-hash
Print the package input digest.

### build | cross,cross-compile,zig,musl,glibc,strip | §6.1 | pionc build
`--release` strips `debug_assert`. Cross: `--target amd64_sysv-gnu.2.28` (glibc floor), `arm64-musl` (fully static), `x86_64-windows-gnu`. Without `CC`, pionc picks Zig (`PATH` / `PION_ZIG`) or distro cross GCC. `--target arm64_apple,amd64_sysv-musl,amd64_win --out-dir dist [--json]` → `dist/<name>-<target>`. `--strip` drops symbols (Zig/llvm-mingw PE lacks them). `CC="zig cc"` / `CC="ccache gcc"` split into words. `E_CROSS_C_SOURCE` / `E_CROSS_LINK` list the package and required target sysroot `[link.<os>] libs`. Cache only Zig in CI (restored inode-keyed global cache always misses). Repeatable `-D KEY=VALUE` (also `run`/`test`) feeds `build_define("KEY")`.

### run | - | §5.10 | pionc run

### diag | deps,ldd,otool,imports,glibc | §6.1 | pionc diag
`deps` lists and gates dynamic dependencies (ELF `NEEDED` + highest `GLIBC_x.y`, Mach-O dylibs, PE import DLLs): `--allow-system`, `--allow <lib,...>`, `--max-glibc 2.28`, `--max-macos 11.0`, `--static` (missing gated fields fail). `wasm-size`: Wasm32 code/dominator/what-if-cut bytes. `native-size`: ELF64/Mach-O64/PE32+ executable sections, per-package `.text` bytes (std C glue as `<pkg> (native)`), direct `init_consts`/`init_chunk_*` body bytes (nontransitive), canon-hash-normalized `--diff` deltas.

### profile | - | §5.9 | pionc profile

### bench | - | §5.8 | pionc bench
`--save`/`--compare` baselines (±3% noise band).
Repeat `--filter` for literal OR (not a regex). Zero matches fail unless `--allow-empty`.
Skips `*_test.pion`: put `bench` blocks in other files such as `*_bench.pion` (0 bytes in `build`/`run`/`test`).

### fmt | - | - | pionc fmt

### test | - | §5.3 | pionc test
Repeat `--filter` for literal OR. Zero matches fail unless `--allow-empty`, `--no-run` or `--affected-from`. `--workspace` (`test`/`check`/`lint`): all members; `unlisted_projects` names uncovered tracked ones.
`--events <file>` streams NDJSON (`run_start`, `unit_start`, `unit_done`, `summary`) beside text or `--json`. Match `unit` to find unfinished batches. No `-` or `--no-run`.
`--report <file>`: the `--json` document, marked, beside text output.
`--affected-from X --write-reach X` runs affected tests; success refreshes X. Repeatable: `--affected-from` (each vouches alone), `--always-filter <s>` (adds matches). Omit `--filter`.
Exit 4: tests passed, `--write-reach` snapshot not written (`--json`: `reach_snapshot`). Exit 5: `--report` not written. Other failures: 1.
A pure test's pass (no IO, clock, threads, mutable globals or `extern "C"` in its reach) is cached in `testres/`; unchanged, it is `ok` without linking or running. `--no-test-cache` (or `PION_NO_TEST_CACHE=1`) runs all.
`--no-run [-o <out>]` builds only (`--json`: paths, ordered names, their source files; no `--isolate`); packages with `[link]` libraries, objects or flags relink each time. `[test] build_bin = true` in `pion.toml` first builds the package executable and sets `PION_TEST_BIN` (`std/cmdtest`).
`--profile[=alloc,rc|alloc|rc|all]` links `libpionrt_prof.a` for in-process `os::budget_counters` / `os::check_budget` assertions (no profile file).

### doc | - | §5.4 | pionc doc

### docs | - | §5.11 | pionc docs

### extract-lean | - | §5.5 | pionc extract-lean

### init | - | - | pionc init

### fetch | - | §6 | pionc fetch

### add | - | §6 | pionc add

### install | go_install,cargo_install | §6.1 | pionc install
Builds and installs a package's release executable in `<prefix>/bin` (`--root`, `$PION_INSTALL_ROOT`, default `~/.pion`): `pionc install ./tool`, `pionc install https://host/repo.git --tag v1 --subdir tools/x`, `pionc install <registry-name>`. Unchanged sources skip reinstall.

### remove | - | §6 | pionc remove

### update | - | §6 | pionc update

### search | - | §6 | pionc search
Reuse registry packages before writing parsers or codecs.

### doctor | - | §6.1 | pionc doctor
`--target <t>[,<t>...] [<project>]`: per-target C toolchain readiness, driver command/version, link-only and runtime C flags. With project, lists packages needing system libraries / `c_sources` inputs from target sysroot.

### cache | - | §6 | pionc cache
Build CAS: `$PION_CACHE_DIR`. Git/registry: `$PION_DEP_CACHE_DIR` or `$PION_GIT_CACHE_DIR`/`$PION_REGISTRY_CACHE_DIR`. Remote HTTP CAS: `$PION_REMOTE_CAS_URL` (`*_TOKEN`, `*_READONLY=1`, `*_TIMEOUT_MS`; off with `--offline`).
CI: `KEY=$(pionc cache key --slot linux --locks pion.lock)`. Restore via `pionc cache key --json` → `restore_prefix`. Before saving run `pionc cache pack-ci --locks pion.lock [--drop-testbin] [--drop-testmeta] [--drop-testres] [--drop-reachfp] [--drop-bin] [--used-since <restore time>] [--max-mb N]`.

### clean | - | §6 | pionc clean

### version | - | - | pionc --version

### help | - | §5 | pionc --help
`pionc <command> --help` or `-h` prints usage without running it. Try `pionc query types -h --json` for `{"ok":true,"usage":"..."}`. After a `run` input or `--`, flags go to the program.

## world — `World`, `#no_io`, threads, Wasm plugins

### World | capability,io,main,fs,files,env,args | §1 | The `World` capability
IO needs an explicit `World`: `pub fn main(world : World) -> Int { io_println(world, "hi"); 0 }`. Without one in scope: `E_CAPABILITY_MISSING` (edit adds `world : World`). Keep domain logic `World`-free. `fs_read(world, p) -> Result[String, String]`, `env_get(world, k) -> Option[String]`.

### os-primitives | clock_monotonic_us,fs_mmap_ro,fs_write_atomic_bytes,monotonic,mmap | §3.1 | Library-mode OS primitives (no `World`)
Also under `--emit-staticlib --no-main`: `clock_monotonic_us() -> Int64`, `fs_mmap_ro(path : String) -> Result[Bytes, String]` (read-only `mmap`-backed `Bytes`, mutation traps), `fs_write_atomic_bytes(path : String, data : Bytes) -> Result[Unit, String]` (temp file + `fsync` + atomic `rename`).

### unsafe | ffi,pointer,forbid_unsafe | §1 | Unsafe operations

Use `unsafe { ... }` around a raw pointer operation or a foreign call whose preconditions have been checked.
`unsafe fn` puts those preconditions on callers.
Set `[unsafe] check = "warn"` or `"deny"` in `pion.toml` to check unmarked operations, or use `#![forbid_unsafe]` to prohibit them in a file.

### #no_io | no_io,render_thread | §1 | `#no_io` / `#render_thread`
No `World`, IO or `scope` (`E_NO_IO_VIOLATION`). Route IO via `Channel` to a worker. File: `#![no_io]` / `#![render_thread]`; package: `[no_io] enabled = true` (alias `[render_thread]`) in `pion.toml` (production only, excludes `*_test.pion`).

### scope | spawn,threads,concurrency | §3.3 | `scope` / `spawn`
`scope(world, fn(s : Scope) -> Unit { spawn(s, fn() -> Unit { let _ = ch.send(1) }) })` runs and joins OS threads. Captures must be `Send`; synchronize with `Channel`/`Mutex`/`AtomicInt`, never `sleep_ms`. Pass `s : Scope` down; storing, returning or capturing it is `E_SCOPE_ESCAPE` (a nested `scope` callback may use the outer one).

### wasm-plugin | wasm,wasm32,wasm_import | §4.4 | Wasm32 plugins
`--target wasm32 --wasm-plugin`: no JS glue; exports `memory`, `extern "C" fn` bodies, `pion_plugin_alloc`/`pion_plugin_free`; imports via `#wasm_import("host", "f")`.

### ffi | extern,c,ptr | §4.2 | C FFI
`extern "C" fn f(p : Int) -> Int = "c_sym"`; `Ptr`, `ptr_alloc`, `cstr_to_str`; link with `-l <lib>`. Raw `Float` slots: `ptr_read_float(p, off) -> Float` / `ptr_write_float(p, off, v : Float)` (bare 32-bit FP load/store; `ptr_read_f32`/`ptr_write_f32` go through `Double`).

### world-builtins | - | §4.2 | `World` built-in signatures
io_print(world, s : String) -> Unit | Stdout: `s` without newline.
io_println(world, s : String) -> Unit | Stdout: `s` plus newline.
io_eprintln(world, s : String) -> Unit | Stderr: `s` plus newline.
io_read_line(world) -> Option[String] | Stdin line minus `\n` / `\r\n`, `None` at EOF.
fs_read(world, path : String) -> Result[String, String] | Whole UTF-8 file.
fs_read_if_exists(world, path : String) -> Result[Option[String], String] | Regular files only. `Ok(None)` only if missing.
fs_write(world, path : String, content : String) -> Result[Unit, String] | Create or truncate.
fs_read_bytes(world, path : String) -> Result[Bytes, String] | Whole file as bytes.
fs_read_bytes_if_exists(world, path : String) -> Result[Option[Bytes], String] | Regular files only. `Ok(None)` only if missing.
fs_write_bytes(world, path : String, data : Bytes) -> Result[Unit, String] | Create or truncate.
fs_append(world, path : String, content : String) -> Result[Unit, String] | Append, creating if absent.
fs_mtime_ms(world, path : String) -> Int64 | Modification time in ms since the Unix epoch, follows links. Any error (including missing): `-1`.
fs_exists(world, path : String) -> Bool | Exists after following links. Dangling link or any error: `false` (`std/fs` `try_exists` reports errors).
fs_is_dir(world, path : String) -> Bool | True for directories.
fs_mkdir_p(world, path : String) -> Bool | Creates directory and parents (`std/fs` `create_dir_all` explains failures).
fs_list_dir(world, path : String) -> Array[String] | Entry names, sorted; empty on error (`std/fs` `read_dir` reports it).
fs_remove(world, path : String) -> Bool | File `unlink`. Directories return `false`, stay intact (use `std/fs` `remove_dir` / `remove_all`).
fs_remove_if_exists(world, path : String) -> Result[Bool, String] | `Ok(false)` only when missing; a directory is an error.
fs_rename(world, from : String, to : String) -> Bool | Renames (`std/fs` `rename` reports the error kind).
fs_size(world, path : String) -> Int64 | Size in bytes, follows links. Any error (including missing): `-1`.
fs_lstat(world, path : String) -> Result[String, String] | `"<kind>|<size>|<exec01>|<mtime_ms>|<dev>"`, kind `file`/`dir`/`link`/`other`, links not followed.
fs_readlink(world, path : String) -> Result[String, String] | A symlink's target (Windows: the fully resolved path).
fs_symlink(world, target : String, linkpath : String) -> Bool | Creates a symlink; always `false` on Windows (use `std/fs` `symlink`).
fs_chmod(world, path : String, mode : Int) -> Bool | Sets permissions. Windows: only read-only attribute via `0o200` (`std/fs` `set_permissions` reports errors).
fs_read_range_nofollow(world, path : String, offset : Int64, length : Int, expected_size : Int64) -> Result[Bytes, String] | Reads a range without following links; `Err("changed")` if the file changed.
clock_now_ms(world) -> Int64 | Wall-clock ms since the Unix epoch.
proc_exec(world, argv : Array[String]) -> Int | Runs `argv` on caller stdio, returns exit code.
proc_exec_capture(world, argv : Array[String]) -> Result[String, String] | `Ok(stdout)` on exit code 0, else `Err("exit <code>: <stdout>")`.
proc_exec_capture_bytes(world, argv : Array[String]) -> Result[Bytes, String] | Exit 0: `Ok(stdout)` as raw bytes, else `Err("exit <code>")`. Discards child stderr.
env_get(world, name : String) -> Option[String] | An environment variable.
args_get(world) -> Array[String] | Command line, program name first (same as `world_args`).
world_args(world) -> Array[String] | Command line, program name first.
world_argc(world) -> Int | Argument count including program name.
world_argv(world, i : Int) -> String | Argument `i` (`0` is program name).

## std — Standard library packages (`pionc docs fs::read_file`, `pionc docs tls::tls_last_io_error`, `pionc docs fetch::cause_kind`)
