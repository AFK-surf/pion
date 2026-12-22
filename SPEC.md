# `Pion` Language & Self-Hosting Compiler Specification (v0.1 Bootstrap)

`Pion` is an Agent-friendly, C-speed, fast-compiling, memory-safe, natively multithreaded systems programming language whose core syntax is a clean, strict subset/evolution of MoonBit.

This spec is the **single source of truth** shared by `runtime/`, `vendor/qbe/`, and `compiler/`. Any change to ABI, runtime symbols, grammar, or JSON schema must update this file in the same commit.

---

## 1. Design Pillars

1. **Zero Cross-Function Inference (Gojo rule)**: Every top-level `fn` and method MUST declare explicit parameter types and return type.
   Local `let` bindings infer types within the function body only.
   No macros, no `comptime`, no higher-kinded types.
2. **Second-Class References & Biased RC (Gojo + Koka/Lean 4)**:
   - No Rust-style `<'a>` lifetime annotations.
   - Heap objects (strings, bytes, arrays, maps, structs, enums, closures) use **Biased Reference Counting**: non-atomic `local_rc` on the owning thread (zero atomic overhead in single-threaded code), transparently promoted to atomic `shared_rc` when frozen/shared across threads.
   - Borrowed function parameters do not bump RC on entry/exit (Perceus-lite borrow elision).
   - **Perceus-lite last-use early drop**: top-level immutable owned heap locals in a straight-line statement block are released immediately after their last syntactic mention (`pion_rc_dec` + slot zeroing) when not pinned by a borrowed array-element view or borrowed struct field-chain binding (immutable or provably unwritten `mut` fields), reclaiming large temporaries before subsequent allocations.
   - **Abort-only panic invariant (Native SSA RC elision) & Wasm32 panic barrier**: on native targets, the runtime abort primitives `pion_panic` and `pion_panic_oob` (`runtime/pion_rt.h`, `__attribute__((noreturn))`) are strictly non-returning process aborts (`abort()`/`_exit(1)`), never recoverable unwinds;
     native QBE SSA post-passes (`cleanup_native_rc_ssa_opts` / `inline_native_rc_ssa_opts` in `inline_rc.pion`) rely on this invariant to cancel matched `pion_rc_inc(%x)` / `pion_rc_dec(%x)` pairs across trap branches (`jnz %c, @trap, @next` where `@trap` contains only pure register ops, safe non-RC-header loads, exact `$pion_panic`/`$pion_panic_oob` calls, and `hlt`, and `@next` has `pred_count == 1` with no `phi`) in both same-block and cross-block CFG analyses unless `PION_J2_DISABLE=3b` (bit `8`) is set.
     On `wasm32`, panics and trapping integer division/remainder instructions (`div`/`udiv`/`rem`/`urem`) throw a host JS exception and the host may catch and re-enter the same Wasm instance;
     therefore Wasm32 SSA RC cleanup (`cleanup_wasm32_rc_ssa_opts`) unconditionally sets bit `8` (`3b`) so both panic/trap branches and trapping integer `div`/`udiv`/`rem`/`urem` instructions act as RC barriers in both same-block and cross-block CFG analyses while keeping same-block safe pair cancellation, non-trap cross-block cancellation, and static immortal RC elimination.
     If recoverable panics / unwinding are ever introduced on native targets, trap-branch RC pair penetration MUST likewise be disabled in lockstep.
     The diagnostic env toggle `PION_J2_DISABLE` (`3`/`3a`/`3b`/`2a`/`shared_cleanup`/`ssa_dedup`/`xblock_rc`/`pir_borrow`/`all`) applies consistently across `pionc build`, `pionc run`, `pionc test`, and `pionc bench` (matching `compiler_fp` so shared dependency `.o` CAS artifacts never diverge).
     Specifically, `pir_borrow` (bit `512`, not included in `all`) disables only the PIR statement-sequence Fusion 2/3/4 borrow-elision branches in `pir_qbe.pion` (including the `borrow_oi_ptr_region` fallback) as an experimental baseline toggle, without altering other RC passes or default output.
     Fusion 2 interior slot pointers, Fusion 3 (including `borrow_oi_ptr_region`) element borrows and Fusion 4 field/local borrows are emitted only after the `#verify` borrow-interval kernel (`borrow_cert_core.pion`) approves the interval rebuilt from typed PIR by `borrow_cert_bridge.pion`.
     In `borrow_oi_ptr_path`, `borrow_cert_bridge.pion`, and `pir_expr_can_defer_rc_inc`, branch-selecting `LIte` expressions are likewise supported by unioning both branches' watched mutable fields and roots and taking the minimum local liveness bound before invoking `borrow_cert_core.pion`.
     String literals (`LLit("string", _, _)`) and pure global constant references (`LConstRef` resolving via `pir_const_sym`) both qualify as immortal/borrowable `LIte` arms in `pir_expr_can_defer_rc_inc`, while `pir_blk_can_defer_rc_inc` keeps its existing `LLit` exclusion for bare block tails.
     A rejected candidate keeps the conservative emission.
     The Lean proof covers only the extracted borrow-interval kernel.
     SSA RC cleanup runs same-block cancellation, cross-block cancellation and static elimination in that order.
     Before each phase commits, `inline_rc_tv.pion` checks its proposed deletions using the optimizer's CFG, unique-definition and safe-address facts.
     On rejection, the compiler keeps every line of the current phase and preserves all changes accepted in earlier phases.
   - **Typed mid-end PIR codegen (`pir_opt.pion` + `pir_closure.pion` + `pir_sroa.pion` + `pir_generics.pion` + `pir_tco.pion` + `pir_runtime_ops.pion` + `pir_qbe.pion`, P2–P5)**: sole QBE codegen backend (legacy AST codegen in `qbe.pion` deleted and `PION_PIR=0` retired in P5-4B;
     `qbe.pion` retains only shared runtime/ABI/layout/driver helpers under `MAX_QBE_LOC = 25000`, a budget on the sum of `qbe.pion` and all its `qbe_p<N>.pion` parts). All functions, methods, `impl` methods, `extern "C"` bodies, monomorphized specializations,
     erased-polymorphic generic bodies, top-level constants, and `test`/`bench` blocks lower through the shared `llbc.pion` IR, run pure PIR-to-PIR optimization,
     HOF & local non-escaping closure beta-reduction, IR-level TCO/TRMA (`pir_tco.pion`), and loop/BCE analysis passes in `pir_opt.pion` + `pir_closure.pion` + `pir_tco.pion`,
     and emit QBE SSA directly in `pir_qbe.pion` + `pir_closure.pion` + `pir_sroa.pion` + `pir_generics.pion` + `pir_decls.pion` (on both native and `wasm32` targets). `PION_PIR_STATS=1` prints `[pir] hits=<N> fallbacks=0` to stderr after codegen commands (`build`,
     `run`, `test`, `bench`, `diag`, `--internal-ws-pkg-worker`). Non-codegen commands (`check`, `lint`, `query`, `doc`, `fmt`,
     `extract-lean`) automatically disable PIR type-table recording for zero overhead.
   - **Monomorphization limits** (native and Wasm32): each package or per-file code generator admits up to 4,096 distinct specializations and 65,536 type argument nodes in total, excluding the optional canonicalization checks.
     Repeated requests for the same symbol count once per queue, including across successive drains for tests and benchmarks.
     Weak specializations skipped because an eligible upstream package already emitted them consume neither specialization nor type argument node budget in the consuming package.
     The member checks of `PION_VERIFY_MONO_CANON=1` emit nothing that ships and spend none of these limits, so the check reaches every member of every class.
     They have a limit of their own, 100,000 checks per code generator, past which the build fails with `E_MONO_LIMIT` rather than pass unchecked.
     Native builds, tests and benchmarks that link several units (the packages of a workspace, the files of one package, a test or benchmarked package and its dependencies) also check the units of each binary against each other under `PION_VERIFY_MONO_CANON=1`, since a linker keeps one copy of a weak symbol by name and never compares ABIs.
     Workspace packages and the files of a package keep their QBE SSA in the CAS as under `PION_KEEP_NATIVE_SSA=1` (a cached object whose SSA is missing is compiled again), while a tested package's SSA and a benchmarked package's SSA are checked as compiled for that run.
     Before linking or reusing a cached binary, every shared function (`export` or `weak`) that several of its units define must have one QBE ABI signature: its return type, each parameter's type, and whether the first parameter is `%__sret`.
     A conflict fails the command with `PION_VERIFY_MONO_CANON cross-unit ABI mismatch for $<symbol>`, naming both units and both signatures, and so does a unit whose SSA cannot be read;
     file-local functions are not compared.
     Before symbol construction, the arguments of each request must fit 1,024 nodes and 64 levels after substitution.
     Count each occurrence of each type constructor or leaf, with roots at level one.
     A flat tuple or `val struct` in a type argument forces specialization for array layout only when the generic's signature, body or generic callees reach an array whose element layout can depend on a type parameter.
     The immediate element can be a type parameter, a tuple of two to eight elements or a `val struct`.
     An option or a heap struct takes one slot regardless of its payload, but arrays nested inside it are checked separately.
     Calling a function value passes boxed tuples and does not itself require an array layout.
     In a generic that uses such an array layout, a direct flat tuple argument is canonicalized by its layout as `_ZT<slot>_ZS<slot>..._ZE`, each slot `_ZO` (RC object) or `_ZW` (8 B scalar), since flat element code depends only on the slot count and RC mask.
     Otherwise a boxed flat tuple shares the object class `_ZO`.
     Inside one body every object argument is a word freed and frozen through its header, so deep freezing, flat elements and value-map keys inside an object argument share one `_ZO` class.
     What they change is how a nested generic call is made: erased or specialized (`qbe_call_needs_mono`), and to which class.
     A generic whose body makes a generic call or takes a generic function value that depends on its type parameters therefore carries those calls in its class name: `_ZC` and 16 hex digits after the type-argument tags (`map_new__mono_String__ZO_ZC<hash>`), the 64-bit FNV-1a hash of each such call as the instance's body makes it (erased with its type-parameter flags or specialized with its `Eq` arguments, and the class of the callee instance, whose body an erased call may inline).
     The calls are those of the generic's lowering with its type parameters left abstract; one that does not lower so shares nothing.
     Two instances share a class only where every nested call agrees, so no member of a class makes a different nested call than its representative.
     A call back into the instance whose calls are being computed reads as itself.
     An instance whose calls reach a cycle of other instances (mutually recursive generics) keeps its concrete symbol, as do the instances on the cycle.
     So does an instance whose calls reach a tree of more than 512 instances (each counted once per path, the instance included), computed before any specialization limit is spent.
     Only complete, acyclic trees within that budget are remembered, each with its size, which a later computation reaching it spends again: no class name depends on which instance a code generator computes first, so every package that emits an instance emits it under one name.
     In a multi-package build an instance body specializes every call to and value of a private generic, in its own package as in an importing one, so the instance makes the same calls wherever it is emitted.
     Every capture-free value of a private generic (one with no captured `%tp_*` flags) has one identity (`physical_equal`), at any type arguments, specialized or erased, taken in its own package or another: the payload word at `+8` of its static header is `$__pion_fnid_<symbol>`, a `weak data` word where native packages or units link together, a `data` word in a single native unit and an empty `weak function` on Wasm32.
     A generic may hold and use maps: a type parameter that reaches a `Map` key stays concrete, and map values share the object classes.
     Keys are found in the parameter and return types that mention a type parameter or are unresolved (a fixed `Map[String, Int]` parameter is not scanned), in written types, map constructions and `Map::set` receivers, through struct and enum fields with their type arguments substituted.
     A type that cannot be scanned in bounded work (one that grows as it is substituted, or a generic nominal type without a declaration) shares nothing.
     A generic with an unresolved key or a `set` call on a receiver that is not a typed map shares no class, nor does one whose own body or signature reaches sync types, handles, trait objects, threads or `#verify`;
     a caller of such a generic calls its concrete instance, which its own class then carries.
     Key-containing arguments with packed values or actual maps never share a class.
     A compound assignment to a field declared with a fixed primitive type does not by itself prevent sharing.
     An `Option` type argument always uses the boxed class of its flat tuple payload with the `Option_` prefix.
     Array stores in a generic body do not prevent canonicalization: adoption into a frozen container goes through the type-independent `pion_rc_freeze`.
     The first excess reports `E_MONO_LIMIT` at the function declaration and stops emission without returning code for that unit.
     The message includes both budget counters and the ten most frequent generic definitions in the specialization queue, breaking ties by first request.
     These bounds apply at code generation time, outside `pionc check`.
3. **Compile-Time Data-Race-Free Multithreading**:
   - Native OS threads via structured concurrency (`scope` + `spawn`), `Channel[T]`, `Mutex[T]`, `AtomicInt`.
   - Every type is statically classified as `Send` or `!Send`:
     - Primitives (`Int`, `Int64`, `UInt`, `UInt64`, `Double`, `Float`/`Float32`, `Bool`, `Byte`, `Int8`, `Char`, `Unit`), `String`, `StrView`, `ImmBytes`, `ImmBytesView`, `ImmArray[T]` (where `T: Send`), the `World` capability (a frozen handle;
       spawned workers capture it explicitly to do IO/TCP), `Channel[T]` (where `T: Send`), `Mutex[T]` (where `T: Send`, or `T` is a *shareable container*: `Bytes`, `Array[E]`, `FixedArray[E]`, or `Map[K, E]` with any valid `Map` key `K` — `String`, scalar integer/char/bool, or immutable pure-scalar tuple/POD struct — whose `E` is `Send` or itself a shareable container, or a `struct` with `mut` fields all of whose fields (`mut` or not) are `Send` or shareable containers (`Option[E]` of a shareable `E` included, so `struct Node { mut next : Option[Node], mut v : Int }` qualifies;
       a struct being checked this way never counts as `Send` itself, so `struct Node { mut a : ImmArray[Node] }` does not), e.g. `Mutex[Stats]` for `struct Stats { mut hits : Int64, mut last : String, log : Array[String], by_key : Map[String, Int] }` — a field of type `Ptr`, a closure, `dyn Trait`, `Strong` / `Weak` or `ImmArray[Array[...]]` keeps it `!Send`;
       e.g. `Mutex[Array[Rec]]`, `Mutex[Map[String, Array[String]]]`, `Mutex[Map[Int, String]]`, `Mutex[Map[Tri, String]]`;
       note `ImmArray[E]` is NOT a `Mutex` shareable container, so `Mutex[ImmArray[Array[Int]]]` is `!Send`), `AtomicInt`, and immutable `struct`/`enum` (no `mut` fields, all fields `Send`) are `Send`.
     - Any `struct` with `mut` fields, `Array[T]`, `FixedArray[T]`, `ImmArray[T]` where `T: !Send`, `Bytes`, `Map[K, V]` are `!Send` by default (must be wrapped in `Mutex[T]`, converted to an immutable `Send` counterpart such as `ImmArray[T]` / `ImmBytes`, or explicitly transferred via `move <ident>` of a **lexically unaliased** local binding tracked in a single-pass uniqueness check: freshly constructed from pure-`Send` or uniquely-moved inputs with no live local, container, struct-field, view, multi-`!Send` destructuring, closure-cell, outer-loop, or escaping-call aliases;
       `move` requires a local variable identifier, outer `let mut` bindings cannot be captured inside `spawn` even with `move`,
       and non-literal `spawn(s, f)` requires `f` to be `Send` or a `Send`-only closure unless uniquely moved). `Strong[T]` / `Weak[T]` are always `!Send`,
       `move` included (§3.3). A container or `mut` struct placed in a `Mutex` (`Mutex::new` / `set` / `unlock(v)` / `update`) or an `ImmArray[T]` sent across threads (`spawn` capture, `Channel::send`,
       `Mutex::new`/`set`) is frozen recursively together with its elements, and every object later stored into a frozen container (`pion_map_set`, array push/store,
       including the inline push fast path) is frozen on insertion, as is every object stored into a field of a frozen struct (`s.f = v`, `mut s.f` write-back, struct-literal fields),
       so elements released on any thread keep an atomic RC.
       Bare `Array` / `Map` outside a `Mutex`, `Ptr` and closures stay `!Send`.
     - Capturing a non-`Send` variable in `spawn` or sending a non-`Send` value over `Channel[T]` is a compile-time error (`E_NOT_SEND`).
     - **Mutable top-level `!Send` globals across threads**: accessing a mutable or escaping `!Send` top-level `let` binding from `spawn` — whether directly,
       through a helper function/method/trait `impl` (including custom `Eq` `==`/`!=` and omitted default-parameter expressions), via a top-level function value (`spawn(s, work)`),
       via a local or top-level closure (even with `move`), or across packages (persisted in `.pionsig` and `.pionstub` via `// @pion-mut-global <key>`) — or shipping a `!Send` value/closure retaining such access over `Channel::send` or `Mutex::new`,
       is a compile-time error (`E_NOT_SEND`). Single-threaded code, `Send` top-level bindings (`Mutex`, `AtomicInt`, `Channel`, `ImmArray`/`ImmBytes`, scalars/immutable structs),
       and private top-level `Array[T]` / `FixedArray[T]` / `Bytes` lookup tables with `Send` element types whose every reference in the package is strictly read-only remain permitted.
       A method call on such a table counts as read-only only when resolved to a read-only sequence builtin.
       The same package-wide analysis determines native global ownership, including private lookup candidates written or allowed to escape in any file.
       When dynamically initialized in single-threaded mode, mutable `!Send` roots stay plain objects of the thread holding tid `1`, so after `pion_enter_mt()` objects stored in them keep non-atomic RC (§4.2 `pion_rc_immortalize`).
       Public scalar `FixedArray` literal tables retain their static layout and belong to tid `1` on native targets (§3.2).
     - **`#any_thread` on bodied `extern "C" fn`**: the optional attribute `#any_thread` / `#[any_thread]` may be placed on any `extern "C" fn` with a body (including non-`pub` callbacks and `c_fn_ptr` targets).
       It asserts a compile-time Pion thread boundary: every parameter type and the return type must be transitively `Send` (using the same `Send` check as `spawn` / `Channel`, without treating a `!Send` `move` parameter as concurrently shareable), and the function's call chain must not reach any mutable `!Send` top-level `let` binding (directly, indirectly, or across packages, even when the package contains no `spawn`).
       Violations are rejected with `E_NOT_SEND` (with no automatic edit).
       Raw pointers (`Ptr`, which are `!Send`) and external C calls are outside Pion's type-system guarantee; `#any_thread` does not claim that arbitrary external C behavior is thread-safe.
       `#any_thread` is a static Pion boundary check and still requires the external host to satisfy the runtime multi-threading contract (§4.2: calling `pion_enter_mt()` and freezing shared handles before concurrent entry — `Send` does not by itself permit unfrozen concurrent sharing without entering multi-threaded mode).
       Unmarked `extern "C" fn` declarations do not enforce `#any_thread`'s `Send` parameter/return check or entry-point taint check;
       existing thread-crossing boundaries (`spawn`, `Channel::send`, `Mutex::new`) still check transitive access through local bodied `extern "C" fn` definitions (code that previously reached mutable `!Send` top-level state from `spawn` via a local bodied `extern "C" fn` migrates by wrapping the shared state in `Mutex`, `AtomicInt`, `#thread_local`, or an immutable `ImmArray` / `ImmBytes`).
       `#render_thread` remains strictly the `#no_io` zero-`World` alias.
4. **Explicit Capability (`World`, Vercel Zero rule)**:
   - Pure functions cannot perform IO, read wall clock, spawn OS processes, or touch the filesystem unless a `World` (or sub-capability) parameter is explicitly in scope.
   - Entry point: `pub fn main(world : World) -> Int` (or `fn main() -> Unit` in pure test mode). Calling IO builtins (`io_println`, `fs_read`, `fs_write`, `clock_now_ms`, `proc_exec`, `env_get`, `args_get`) without a `World` value in scope is a compile-time error (`E_CAPABILITY_MISSING`).
   - Network and time primitives (`tcp_listen`, `tcp_local_port`, `tcp_accept`, `tcp_connect`, `tcp_read`, `tcp_write`, `tcp_close`, `sleep_ms`) take the `World` value as their **explicit first argument**;
     a `World` merely in scope is not enough (`E_CAPABILITY_MISSING`).
   - Function/method attributes `#no_io` / `#[no_io]` and their alias `#render_thread` / `#[render_thread]` enforce a compile-time zero-`World` boundary (intended for GUI render threads and non-blocking callbacks): annotated functions, `impl` methods, and any nested closures inside them cannot accept a parameter, or reference a binding, whose type is or carries `World` (directly, or through a struct / enum field, tuple, `Option` / `Result` / container element or callback signature), or call `World` IO builtins / runtime primitives / `scope`, or library-mode filesystem IO primitives (`fs_mmap_ro`, `fs_write_atomic_bytes`) (`E_NO_IO_VIOLATION`, with no `world : World` insertion edit). Non-`World` `extern "C"` FFI, `Channel`, `Mutex`, `AtomicInt`, and pure computation remain allowed.
     `#no_io` on a bodied `extern "C" fn` applies the same rules to its body.
     The file-level inner attribute `#![no_io]` (alias `#![render_thread]`) marks every top-level `fn`, inherent method, `impl` method, bodied `extern "C" fn` and top-level `let` initializer of its file (and thereby their nested closures) `#no_io` (body-less `extern "C" fn` imports stay allowed);
     file-level `#![...]` attributes are rejected inside an `impl` block (parse error);
     `[no_io] enabled = true` in `pion.toml` (§6) applies it to every production source of a package.
5. **Agent-First Compiler Interface**:
   - `pionc check --json <path>` — compact JSON diagnostics (`file`, `line`, `col`, `code`, `message`, `expected`, `found`, `fixit`, plus machine-applicable `edits` when an exact patch is known), one object per diagnostic inside `{"ok":bool,"diagnostics":[...]}` (§5.1).
   - `pionc query defs|sig|callers|deps|analyze --json <path>` — structured symbol table, exported signatures, call graph, package dependency graph, and typed analysis export (`types`, `fns`, `closures`, `externs`, `tests`, `consts`);
     `<path>` may be a file, a package directory, or a whole `pion.toml` workspace (§5.2).
   - `pionc test --json <workspace>` runs every local package's tests in one report (§5.3);
     `pionc init <dir>` scaffolds a package that is check/test/run/fmt-clean;
     the standard library ships with the toolchain (`os = { std = true }`, resolved offline, never pinned in `pion.lock`, §6);
     `pionc fetch [dir]` resolves git dependencies and writes `pion.lock`;
     `pionc add [--dev]` / `pionc update` edit `pion.toml` (`[dependencies]` / test-only `[dev-dependencies]`) and re-resolve from paths, git URLs or a git-index registry, and `pionc search` queries a registry's package catalog (§6).
   - `pionc doc [-p <pkg>]... [--filter <substr>] [--target <t>] [--json] <path>` — the public API (every `pub use` with resolved target signature, `pub` struct/enum/trait/extern fn/fn/const, `impl`, and first-line `///` doc comments) of a file, directory or whole `pion.toml` workspace in one call (§5.4).
   - Contracts: `debug_assert(cond, msg)` — active in dev builds and default `pionc test`, stripped to 0 bytes in `--release` (`build --release`, `run --release`, `test --release`);
     it is an expression of type `Unit` and may stand in expression position (e.g. a `match` arm body).
6. **Sub-150ms Incremental Compile, Tiny Binaries, Zero `target/`**:
   - Package-level separate compilation via `.pionsig` compact interface files: editing a function body without changing its `pub` signature yields 100% cache hit on downstream packages.
   - **Global Content-Addressed Cache** (`$PION_CACHE_DIR`, default `~/.cache/pion/cas`), LRU-evicted (`$PION_CACHE_MAX_MB`,
     default 2048). **NEVER writes a `target/` or `_build/` directory inside the source tree.** Every CAS bucket (`sig/`, `usig/`, `ssa/`, `obj/`, `rt/`, `bin/`, `testbin/`, `testmeta/`, `testres/`,
     `benchbin/`, `lean/`) is tracked in `index.tsv` (using prefixes `nativebin:`, `wasmbin:`, `testbin:`, `testmeta:`, `testres:`, `benchbin:`, `usig:`, `fsum:`, `lean:`,
     or bare hash keys) and cleaned by `pionc cache clear`/`clean`.
     When total indexed bytes stay within `$PION_CACHE_MAX_MB` (`total <= max_bytes`), eviction is a no-op (zero entries removed).
     When `total > max_bytes`, unprotected entries are evicted in global LRU order down to the 80% watermark, breaking same-timestamp ties by evicting final-linked executables (`nativebin:`, `wasmbin:`, `testbin:`, `benchbin:`) before reusable `sig/`/`obj/`/`testmeta:`/`testres:` artifacts (always respecting active pins and returned `keep_keys`, and recomputing remaining disk bytes + reporting `failed_evictions` if any file fails to unlink).
     Outside `index.tsv.lock`,
     a snapshot-based self-healing orphan sweeper (`drv_cas_sweep_orphans`) treats the bucket directories as the truth and `index.tsv` as their cache.
     Every finished artifact is published under a temporary name and renamed into place, so a regular file that no row owns (ownership is per file, through the rows' file lists `cas_key_files`,
     the same live set the sweeper keeps, looked up through the few keys that can own a name, `cas_file_owner_keys`) and whose name a key owns (`cas_adoptable_key`, checked against that key's file list: `<key>.o`/`.objs`/`.cmeta`/… in `obj/`, `testbin:<name>`,
     `testmeta:<name>.tsv`, `testres:<64 hex>`, `nativebin:`/`wasmbin:` in `bin/`, `usig:`/`fsum:` in `usig/`, …) non-empty or empty in a format that may be (`cas_artifact_may_be_empty`: `sig/*.pionsig`/`*.pionstub`,
     `usig/*.sig`/`*.stub`/`*.fsig`, `*.syms`) — published by a run killed before it wrote the index, or restored by CI `actions/cache` without its row and with an old mtime — is adopted into `index.tsv` at any age with its on-disk size and clamped `mtime`,
     and afterwards leaves the CAS only through LRU eviction;
     adoption and deletion are one decision per file under `index.tsv.lock`, so no adoptable file is ever unlinked first.
     The same pass (one listing per bucket, with sizes) re-sizes a row whose files add up to another size (a key adopted from part of its files whose publisher was killed before it recorded the rest) and drops a row that holds no file at all (a ghost row would only inflate the LRU total and push real files out), both only once every bucket the row's key can hold files in (`cas_key_buckets`) was listed;
     while one of them cannot be listed the row stays exactly as it was, bytes included.
     A one-run private test link (`testbin/uctmp_*`) is never adopted.
     Only unindexed files that no key owns, or that are empty in a format that may not be, go, once older than the grace window (this second phase never touches a transient name, see below, nor `.lock` files, dotfiles, directories, symlinks/reparse points, or active peer-pinned artifacts;
     `10 min` on automatic post-run sweeps, rate-limited to `>= 10 min` or `>= 60 s` on eviction;
     `60 s` on explicit `pionc cache prune`, which also adopts before LRU trimming so budget enforcement applies immediately).
     Every temporary file or directory the compiler writes is named `<final>.tmp.<tag>` (`drv_tmp_path`, the only place such a name is built: `check-invariants.sh` §12), so one recogniser (`drv_pack_ci_is_transient_name`) covers them all, by exact shape, never by a substring: `<x>.tmp.<tag>` with `<tag>` a `drv_tmp_tag` (`<ms>_<12 hex>`) plus at most one suffix (`_<n>`, `.<n>`, `.filelist`, `.rsp`, or a derived `.syms` / `.s` sidecar) at the end of the name, `.pion_ld.<pid>.<seq>`, `.pion_ws.<pid>.<seq>`, `.reaping.<n>[.<n>…]`, and the `<x>.s.<tag>` / `<x>.ssa.<tag>` / `<x>.raw.<tag>` / `.pion_uc.<tag>` names of older compilers.
     A finished artifact whose name merely contains such a part (a package `report.tmp.old` gives `bin/report.tmp.old_<16 hex>`) is an artifact: artifact names end in a key or `_<16 hex>` plus an extension, which no tag tail matches.
     Only the third phase removes them, one path shared by `pionc cache pack-ci`, `pionc cache prune` and the end-of-run sweep (`drv_cas_reap_transients`): only while no other CAS session is live (a live session may still write or read any temporary name, whatever its age;
     age alone is never evidence that its owner is gone), re-checked under `index.tsv.lock` for each directory (the CAS root and every bucket) and that directory's batch removed before the lock is released;
     a session registers its pin under the same lock (`drv_cas_pin_open`) before it writes any temporary, so one that starts meanwhile is either seen live or has written nothing yet.
     When a temporary goes, by path:

     | path | removes a transient |
     |---|---|
     | `pionc cache pack-ci` | at once (no age) |
     | `pionc cache prune` | once its mtime is 10 min old (`drv_cas_transient_grace_ms`) |
     | end-of-run sweep | once its mtime is 10 min old (`drv_cas_transient_grace_ms`) |

     Known gaps: a few paths write a temporary in the CAS without a registered CAS session (the `hstat/` prelude of a manifest-less multi-file `pionc build`, the merged symbol file a native workspace `--profile` build writes after its inner pin is closed, the runtime `pionc cache key` compiles for Windows MSVC with an empty pin, and the rate-limit stamps of `prune` and the end-of-run sweep), so a temporary of theirs that exists while `pack-ci` runs may be removed.
     After a rerun on the original CAS, until the next sweep, `pack-ci` or `prune`, the index may undercount the test objects of `testmeta` hits.
     Concurrent `pionc` processes sharing `$PION_CACHE_DIR` coordinate per-key via `$PION_CACHE_DIR/inflight/sf_<key>.lock` (`PION_CAS_SINGLEFLIGHT`, enabled by default;
     `=0` disables) on paths that publish each package's primary CAS artifact immediately during the DAG (`--target wasm32` on all targets, and direct-obj Native builds with `--jobs >= 2`;
     deferred-`.o` paths such as `--jobs 1`, `PION_NO_DIRECT_OBJ=1`, `--emit-asm`, or non-direct-obj targets bypass singleflight to avoid whole-build head-of-line blocking): each package acquires its exact key lock (zero false sharing across unrelated packages/builds;
     the lock is always the package's `K0`, so a package with compile-time builtins is built under its `K0` lock while its artifacts go to its `K1`, and a process that comes in at `K1` through `obj/K0.emb` waits on that same lock),
     blocks only when holding zero singleflight locks (strict lock hierarchy `sf_<key>.lock` → `{index.tsv.lock, .gc.lock}`, guaranteeing deadlock freedom and OS kernel release on `SIGKILL`),
     re-probes CAS after waking (`[cas-sf] WAIT`/`HIT-AFTER-WAIT` under `PION_CAS_TRACE=1`) and also under a lock it took without waiting,
     since a peer may have published and released between its miss and its lock (`HIT-AFTER-LOCK`), and, for a package with compile-time builtins (whose artifacts are under the `K1` its recorded requests give,
     never under the `K0` it missed), re-resolves the key from the requests a peer recorded since its miss and looks it up again under `K1` (`REDIRECT-AFTER-LOCK`),
     and releases each package's lock immediately once its primary CAS artifact publishes.
     Lock files are never unlinked on release;
     unindexed `>1 h` stale locks in `inflight/` are swept outside `index.tsv.lock` on eviction and periodically (`>= 10 min`) via `trylock` + `unlock` + `remove` (any narrow unlock-to-remove race is benign and at worst causes one redundant compilation). Deterministic scaling and parallel telemetry are emitted when `PION_SCALE_METRICS_OUT=<path>` is set (`ws_dag` records `sf_waits`, `sf_wait_ms`, worker dispatch, and fallback counters), and `PION_STRICT_PARALLEL=1` fails fast on unexpected serial fallback (`PION_TEST_CAS_SF_BARRIER`, `PION_TEST_CAS_SF_BARRIER_PKG`, `PION_TEST_CAS_SF_WAIT_FIFO`, `PION_TEST_CAS_SF_MISS_PAUSE`, `PION_TEST_CAS_SF_MISS_PAUSE_PKG`, `PION_TEST_CAS_SF_EMB_PAUSE`, `PION_TEST_CAS_BATCH_PIN_BARRIER`, and `PION_TEST_CAS_BATCH_PIN_PREFIX` are internal FIFO test hooks).
   - **Dev backend**: emits per-package **QBE IL** → vendored `qbe --obj` writes the object file directly for 9 of 11 native targets — all 6 ARM64 targets (`arm64_apple`, `ios_arm64`, `ios_sim_arm64` Mach-O with `LC_BUILD_VERSION`;
     `arm64_win` PE/COFF with `--seh` ARM64 `.pdata`/`.xdata` & BIGOBJ;
     `arm64` / `android_arm64` ELF64 with `$x`/`$d` mapping symbols, `STV_HIDDEN`, & `SHN_XINDEX`) plus `amd64_win` (PE/COFF x64 with `--seh` `.pdata`/`.xdata` & BIGOBJ) and `amd64_sysv` / `android_x64` (ELF64 x86-64 with `STV_HIDDEN` & `SHN_XINDEX`) — with no `as`;
     only `amd64_apple` and `rv64` lower via `qbe -t <arch>` → target `cc -c` → `ld`/`cc` + prebuilt `libpionrt.a`. `--emit-asm` or `PION_NO_DIRECT_OBJ=1` falls back to `qbe` text + assembler.
     Frames and tail calls on every ARM64 and x86-64 target except Windows (text and `--obj` emit the same frame and tail-call sequences).
     x86-64 already omitted `%rbp` in a leaf (`fn->leaf`: no call), spills and callee-saved registers included;
     a function with calls now also keeps no frame when it has no stack slot, no callee-saved register and every call becomes a tail call: no `%rbp` on x86-64, and on ARM64 (leaves included, where `x30` must also never be named) neither `x29` nor `x30` is saved.
     A direct call (`$sym`, no offset, not thread-local) may become `b sym` / `jmp sym` (`R_AARCH64_JUMP26`, `ARM64_RELOC_BRANCH26`, `R_X86_64_PLT32`) after the epilogue when it ends a block whose return follows in that block or through at most 4 empty blocks, with nothing emitted between them, and the function's returns all name registers the call returns (a function returning nothing takes any callee);
     it does so only where the function's code does not grow (a call followed by its own return always shrinks;
     calls that jump to a shared return block are taken together when that block then dies and the bytes do not grow, else one by one where their copy of the epilogue costs no more than the call and the jump it replaces), and always when every call becomes one and the function then keeps no frame.
     A function that takes a stack slot's address, allocates dynamically, is variadic or builds a pointer from `sp` (stack arguments) keeps every call, and an empty return block only tail jumps reach is not emitted.
     Windows (`arm64_win`, `amd64_win`) keeps every frame and call for its `.pdata`/`.xdata` unwind codes.
     After register allocation, blocks that jump to the same block and end with the same instructions (constants and memory operands compared by value) keep one copy of that common tail, which they jump to (`vendor/qbe/spill.c` `merge_jmp_tails`, on every target): every path still runs the same instructions in the same registers, a cut never separates CPU flags from their reader or a blit's halves, a group merges only when it saves instructions, and blocks inside a loop or jumping to a threaded jump-table dispatch stay apart.
     On ARM64 a conditional jump on one bit of a register (`and` with a power of two compared with zero) is one `tbz` / `tbnz` (bit 0–31 on `wN`, 32–63 on `xN`) instead of `tst` + `b.cond` wherever its target lies within the ±32 KiB `tbz` reaches: a layout counting 4 bytes per instruction and per block admits the branches it puts within 28 KiB, and the exact layout of the object encoder then drops each that does not reach ±32 KiB, emitting again until all do (text asm runs the same layout-only passes where the function's `arm64_est_fn_bytes` bound exceeds 32 KiB, and takes from them whether the function is emitted far, so it emits the same bytes);
     Windows takes it only in functions under that 32 KiB bound, and a function emitted far never.
     ARM64 functions start with `bti c` (`hint #34`) only on ELF (`arm64`, `android_arm64`): Apple platforms never enforce BTI, so `arm64_apple` / `ios_*` functions start without it (Windows never had it).
     On every ARM64 target the move back of the move just emitted (`mov xA, xB` then `mov xB, xA`) is not emitted: both class `l`, general registers, the first emitted on its own and the real instruction right before the second in the same block, or the last of the block that falls into this one when that block is this one's only predecessor (no label between);
     class `w` moves, which clear bits 32–63, never take part (`vendor/qbe/arm64/emit.c` `arm64_moveback`).
     On ARM64 `mov x0, xN` followed (only `nop` / `dbgloc` between) by a direct call of `pion_rc_dec` or `pion_rc_inc` is one `bl pion_rc_{dec,inc}_xN` (`b` for a tail call), a runtime stub that moves `xN` into `x0` and branches to the function, for `x1`–`x15` and `x19`–`x28` (never `x16`/`x17`, which a linker veneer may clobber, `x18` or `x30`;
     `arm64_rcstub`);
     a tail call of a function with a frame keeps its move for a callee-saved register that function saves, which its epilogue reloads before the branch.
     The register set is checked against the runtime's stubs by `scripts/check-invariants.sh` (`[rc-stubs]`).
     On every x86_64 target the move back of the move just emitted (`movq %rA, %rB` then `movq %rB, %rA`) is not emitted under the same rule: both class `l`, general registers other than `%rsp` / `%rbp`, adjacent in one block or across the fall-through (`jmp` elided) into a block whose only predecessor is the one before;
     class `w` moves (`movl`, which clears bits 32–63) never take part (`vendor/qbe/amd64/emit.c` `amd64_moveback`, shared by text asm and `elf.c`).
     On `amd64_sysv` ELF `movq %reg, %rdi` followed (only `nop` / `dbgloc` between) by a direct call of `pion_rc_dec` or `pion_rc_inc` is one `call pion_rc_{dec,inc}_<reg>` (`jmp` for a tail call), a runtime stub that moves `<reg>` into `%rdi` and jumps to the function, for `%rax`, `%rcx`, `%rdx`, `%rsi`, `%r8`–`%r11`, `%rbx` and `%r12`–`%r15` (never `%rdi`, `%rsp` or `%rbp`;
     `amd64_rcstub`);
     a tail call keeps its move for a callee-saved register the function pushed, which its epilogue pops before the jump, and for `%r11`, which the epilogue of a frame over 2 GiB writes;
     startup code (`main` and the constant initializers that go to `.text.startup.<sym>`) keeps its moves: it runs once, and a stub costs 8 bytes per register a program calls it for against 3 saved per call, so `hello`, whose only RC call is in `main`, would grow.
     On Windows COFF, `amd64_win` applies the same rule with `%rcx` as the argument and `%rdi` in the stub set in place of `%rcx`.
     Both Windows targets keep startup moves and call the stubs before the epilogue, preserving unwind information and stack layout.
     Each stub occupies its own discardable COMDAT and tail-branches without touching the stack.
     Both x86_64 register sets are checked against the runtime's stubs by `scripts/check-invariants.sh` (`[rc-stubs-x64]`).
     On native host Linux ELF links (`--sysroot` unset, `COMPILER_PATH` unset, no explicit `-fuse-ld*`/`--ld-path*`/`-B*`/`-T`/`--script`/`-r` link flag, no `LD_RUN_PATH` — a GNU ld contract lld ignores), `pionc` automatically probes for `ld.mold` (Clang `>= 12` or GCC `>= 12`) then `ld.lld` (Clang `>= 4` or GCC `>= 9`) via `--version` (zero extra `$CC` invocations;
     cached in `$PION_CACHE_DIR/ccver/`), passing `-fuse-ld=mold` / `-fuse-ld=lld` to executable, test, bench, and `--emit-cdylib` links and hashing the selected linker identity and version into the CAS link key (`PION_NO_FAST_LD=1` disables auto-selection and uses the system default linker).
     With either it also passes `-z keep-text-section-prefix` (never to a Zig driver: Zig 0.17.1 rejects it, so Zig-linked programs keep input order): QBE's ELF writers put each function in its own `.text.<sym>` section, except `main` and the compiler-generated constant initializers it runs before user code (`pion_init_const*`, `pion_icp_*`, `pion_unit_init_all_*`, and `pion_[pkg_<p>_]init_consts`, `…init_consts__body`, `…init_chunk_<n>`), which go to `.text.startup.<sym>`;
     GNU ld's default script, and lld and mold only with that flag, place them together, so startup faults in a few `.text` pages instead of one fault-around window per initializer.
     QBE's ELF writers (`amd64_sysv`, `android_x64`, `arm64`, `android_arm64`) also emit an `SHT_LLVM_ADDRSIG` `.llvm_addrsig` section (`SHF_EXCLUDE`, so no linked image carries it) listing every symbol defined in a non-executable section and every symbol a relocation other than a direct call or tail jump refers to: data and string literals keep distinct addresses, and so does every function whose address is taken (a named function value's header, a vtable, `c_fn_ptr`), since `physical_equal` tells distinct named functions apart even with identical bodies.
     So with lld or mold (and on Android through the NDK's own clang, which links with lld, made explicit with `-fuse-ld=lld`) `pionc` also passes `-Wl,--icf=safe` to executable, test, bench and `--emit-cdylib` links, folding functions reached only through direct calls whose code and relocations are identical (mostly monomorphized copies);
     never to GNU ld or a Zig driver, nor under `--profile` (every sampled frame keeps its own name), `--no-gc-sections`, a user `--icf=` flag or `PION_NO_ICF=1`, and the flag is part of the CAS link key.
     - **Strict `jnz`/`jtbl` `w`-class codegen invariant**: because QBE `jnz`/`jtbl` inspects only the low 32 bits of its argument, Pion codegen (`qbe.pion`) MUST pass only `Kw` (`w`-class) temporaries (or constants) to every `jnz` and `jtbl` (testing 64-bit pointers, lengths, booleans, and `%tp_*` generic flags via explicit `=w cnel %x, 0` first). Vendored `qbe` preserves upstream default semantics for Stage 0 seed compatibility and adds an explicit strict gate (`--strict-jnz` / `-strict-jnz` / `PION_QBE_STRICT_JNZ=1`) that rejects any non-`w` temporary operand to `jnz`/`jtbl`;
       `pionc` passes `--strict-jnz` on every QBE invocation and `wasm.pion` enforces the equivalent `WASM_TY_I32` check on every `jnz`/`jtbl` at module entry.
   - **Multi-target & library outputs**:
     - Host auto-detection (`$PION_TARGET`, else `$OS == Windows_NT`, else in-process POSIX `uname(2)` via `pion_cli_uname_sm`, falling back to MSYS `uname -sm` only on a Windows-built `pionc`): macOS ARM64 (`arm64_apple`), macOS x86_64 (`amd64_apple`), Linux x86_64 (`amd64_sysv`), Linux ARM64 (`arm64`), Linux RISC-V 64 (`rv64`), Windows x86_64 (`amd64_win`), Windows ARM64 (`arm64_win`;
       a Windows `pionc` targets its own architecture (`pion_cli_is_windows`), a non-Windows one under `OS=Windows_NT` / MSYS `uname` reads `PROCESSOR_ARCHITEW6432` / `PROCESSOR_ARCHITECTURE`, because MSYS2's x86_64 runtime reports `x86_64` on ARM64 hosts).
     - Cross targets: `--target arm64_apple|amd64_apple|amd64_sysv|amd64_win|arm64_win|arm64|rv64|ios_arm64|ios_sim_arm64|android_arm64|android_x64|wasm32`, with optional `--sysroot <dir>` (`-isysroot` on Apple, `--sysroot=` on ELF;
       iOS defaults to deployment target `16.0` overridable via `$PION_IOS_DEPLOYMENT_TARGET`/`$IPHONEOS_DEPLOYMENT_TARGET` and auto-probes `xcrun --sdk iphoneos|iphonesimulator --show-sdk-path`;
       Android auto-probes `$PION_ANDROID_CC`, `$ANDROID_NDK_HOME`, `$ANDROID_NDK_ROOT`, `$ANDROID_HOME/ndk`, `$ANDROID_SDK_ROOT/ndk`, `$HOME/Library/Android/sdk/ndk`, `$HOME/Android/Sdk/ndk`, and fails cleanly if no NDK/CC is configured;
       cross targets auto-compile and cache `runtime/pion_rt.c` as a target-specific `.a` in CAS when `PION_RT_LIB` is unset or points to a runtime built for a different object format/architecture/platform (inspecting the first object member in `.a`/`.o`, distinguishing Linux vs Android ELF via `__errno_location`/`__errno`, and failing open on unrecognized/universal-fat/bitcode formats), fail with a target-mismatch error at link time if no matching runtime can be located or built, and never invoke `$CC` for a cross runtime on `--emit-obj`/`--emit-staticlib`/`--no-main` non-linking builds;
       Windows auto-links `-lws2_32`, links executables with a 16 MB main-thread stack (`-Wl,--stack,16777216`;
       MinGW defaults to 1 MB), spawns `scope` threads with 8 MB stacks, and omits `-fPIC`/`-rpath`;
       when `CC` targets Windows MSVC (`PION_WIN_ABI=msvc`, `clang-cl`, or `cc -dumpmachine` containing `msvc`), `pionc` auto-derives `clang++`, translates `-mwindows`/`-mconsole`/`-Wl,--stack,N` to `/SUBSYSTEM:*`/`/STACK:*`, adds `-fuse-ld=lld`, omits `-lm`/`-lpthread`, passes `qbe --seh` so every framed Win64 function carries Microsoft x64 unwind tables (`.pdata`/`.xdata` attached to associative COFF COMDAT `one_only,<sym>` sections, which `lld-link /OPT:REF` keeps for live functions and drops with dead functions;
       MinGW builds omit them because GNU ld `KEEP()`s every `.pdata` and would defeat `--gc-sections`), and auto-compiles `runtime/pion_rt.c` into CAS when `PION_RT_LIB` is unset). `amd64_win` code follows the Microsoft x64 ABI: `xmm6`–`xmm15` (all 128 bits) and `rbx rbp rdi rsi r12`–`r15` are callee-saved, `%rsp` is 16-byte aligned after every prologue, and the prologue order (pushes, one allocation, `%rbp` frame at offset 0, `movups` xmm saves) is the one the unwind codes describe.
       `arm64_win` (Windows on ARM64, COFF) shares the Windows driver rules above (`-lws2_32`, 16 MB stack, MSVC detection and `qbe --seh`;
       `CC` defaults to `clang` — llvm-mingw, MSYS2 CLANGARM64 or MSVC Clang, as Windows ARM64 has no native MinGW GCC — and must target `aarch64-*-windows-*`, e.g. `aarch64-w64-mingw32-clang` or a `zig cc -target aarch64-windows-gnu` wrapper) and follows AAPCS64 with the Microsoft deltas: `x18` is the TEB pointer and is never read or written (QBE reserves it;
       store-offset scratch is `x17` / `d31`), a variadic call uses no SIMD/FP registers and no HFA rule for any argument (named ones included): every argument travels in `x0`–`x7` and then 8-byte stack slots (floating-point values as raw bits in general registers), a variadic callee homes `x0`–`x7` directly below the caller's stack arguments and `va_list` is a `char *` into that contiguous area, symbols carry no leading underscore, addresses are formed with `adrp` + `add :lo12:` on the bare symbol (constant offsets added separately, since COFF keeps relocation addends in the 21-/12-bit instruction immediates), and fixed-point `dtosi`/`stosi` use the saturating `fcvtzs`/`fcvtzu` like the other ARM64 targets.
       Frames: `stp x29, x30, [sp, #-N]!` (or `sub sp` then `stp ..., [sp, #-16]!` above 504 bytes), the callee-saved `x19`–`x28` / `d8`–`d15` the function uses at `sp + 16 + 8k` (consecutive pairs as `stp`), then `mov x29, sp`;
       a frame of 4 KB or more first touches every 4 KB page below `sp` top-down with an inline `x16`/`x17` loop (Windows commits the stack behind a single guard page;
       no `__chkstk` dependency);
       epilogues undo the same steps.
       Under `--seh` every prologue and epilogue instruction carries exactly one ARM64 unwind directive (`.seh_save_fplr_x`, `.seh_stackalloc`, `.seh_save_regp`/`.seh_save_reg`, `.seh_save_fregp`/`.seh_save_freg`, `.seh_set_fp`, `.seh_nop` for probe instructions, between `.seh_proc`/`.seh_endprologue` and `.seh_startepilogue`/`.seh_endepilogue`), so Clang emits `.pdata`/`.xdata` (packed when canonical) that `lld-link /OPT:REF` keeps only for live functions;
       C++ exceptions and SEH unwind through Pion frames with the callee-saved registers restored.
       Its `libpionrt.a` (`scripts/build-runtime.sh`: Clang `-Os -fno-addrsig`, `llvm-ar --format=gnu` — llvm-ar's default COFF archive format adds a second MSVC linker index) is gated, like every platform, on its code + read-only data (`text+rodata` in `benchmarks/example-size.tsv`, excluding initialized writable `.data` and `.bss`), not on the archive, whose COFF ARM64 object also keeps one 10-byte relocation per inter-function call and per `adrp`/`add` pair that no program links.
     - **WebAssembly (`--target wasm32`)**: zero-toolchain direct `.wasm` binary emission from QBE SSA (`compiler/src/core/wasm.pion`) requiring no `emcc`/`wasi-sdk`/`wasm-ld`;
       runs in Browser and Node.js via the zero-dependency ES module `runtime/pion_wasm_rt.mjs` (`pionc run --target wasm32` invokes `node runtime/pion_wasm_rt.mjs` with `$PION_WASM_RT` override) using byte-for-byte identical linear-memory layouts to 64-bit `pion_rt.h`. Bidirectional runtime ABI handshake (`PION_WASM_RT_ABI = 6`): emitted modules export immutable `i32` global `__pion_wasm_rt_abi = 6` (checked by `bindExports`,
       throwing on mismatch) and non-zero-import modules import zero-arg sentinel `pion_rt.__pion_rt_abi_v6` pinned via the Wasm `start` section (Section 8) so `wasm-opt -Oz` never strips it,
       causing stale `pion_wasm_rt*.mjs` hosts to fail immediately with `WebAssembly.LinkError`. Optional `--wasm-names` (on `pionc build`/`run`,
       default off for zero `--release` overhead) appends the standard WebAssembly `name` custom section (subsection `1`, Function Names;
       preserved via `wasm-opt -g` when `wasm-opt` is active) for CPU profiling and per-function size analysis, and is included in the Wasm32 binary CAS key.
        - **Web Wasm Official Host Bridge (`runtime/pion_wasm_rt_web.mjs`) & `--emit-web-rt`**: `pionc build --target wasm32 --emit-web-rt [<path.mjs|.js>]` (or `--emit-web-rt=<path.mjs|.js>`;
          the destination path must end with `.mjs` or `.js` ASCII case-insensitively and must not be an existing directory;
          bare `--emit-web-rt` only consumes the next argument when it does not start with `-` and ends with `.mjs`/`.js`, otherwise uses the default output `<dir_of_-o>/pion_wasm_rt_web.mjs` or `./pion_wasm_rt_web.mjs` when `-o` is omitted;
          rejected on non-`wasm32` targets or when the POSIX symlink-resolved, ASCII case-folded destination collides with any build output, input path, or loaded source file) emits the compiler-matched `pion_wasm_rt_web.mjs` (verifying that the first non-whitespace, non-comment statement is `export const PION_WASM_RT_ABI = <WASM_RT_ABI_VERSION>;` terminated by `;`;
          located via `$PION_WASM_WEB_RT`, sibling of `$PION_WASM_RT`, `share/pion/pion_wasm_rt_web.mjs`, or `runtime/pion_wasm_rt_web.mjs`). Each `createPionRuntime(opts)` instance exports strictly instance-bound helpers (zero module-global shared state): `readStr(obj)` / `readUtf8(obj)` (alias, returns JS `string`), `mkStr(jsStr)` (returns `RC=1` Pion `String` handle;
          release via `rcDec(obj)` or pass to a consuming Pion function), `mkCStr(jsStr)` (allocates NUL-terminated UTF-8 raw buffer returning `BigInt` `Ptr`;
          release via `freePtr(ptr)`), `readBytes(obj)` (returns an independent copied `Uint8Array`, safe across `memory.grow`), `mkBytes(uint8Array)` (copies via `new Uint8Array(src)` first if the input view aliases the runtime's own Wasm linear memory, then returns an `RC=1` Pion `Bytes` handle;
          release via `rcDec(obj)` or Pion ownership transfer), `freePtr(ptr)`, `rcDec(obj)`, `rcInc(obj)`, and `syncMemory()`. `createPionRuntime({ extraImports, hostFns })` merges custom host import namespaces via `extraImports` (throwing an `Error` if `extraImports` attempts to override the reserved `pion_rt` namespace, preserving `__pion_rt_abi_v6` enforcement) and registers `extern "C" fn` host callbacks into `imports.pion_rt` via `hostFns` (throwing if any key overrides a built-in `pion_rt` symbol or is not a function).
        - **Wasm32 Math, `fflush`, Self-Contained Core Heap/RC, On-Demand Pure-Wasm Container/Sync/Hash & Fixed-Width `+simd128` Runtime & `Double::to_string()` Parity**: for non-profiled builds,
          `fabs`/`fabsf`/`floor`/`floorf`/`ceil`/`ceilf`/`trunc`/`truncf`/`sqrt`/`sqrtf` (and `pion_math_abs`/`floor`/`ceil`/`sqrt`) lower directly to 1-byte Wasm float instructions (emitting an on-demand 5-byte internal wrapper only when a symbol's address is taken via `c_fn_ptr` or static data),
          `round`/`roundf` lower to pure-Wasm C99 tie-away-from-zero helpers, core heap/RC primitives (`__pion_raw_alloc`/`__pion_raw_free` with unified 288-byte `__pion_slab_ctl`: 9 slab classes `<= 512 B` at `+0..+35`,
          active bump arena `(bump_ptr, bump_end)` at `+36/+40` separated from Frontier high-water `heap_top` at `+280`, 18 O(1) medium size-class buckets `528 B..196,624 B` at `+96..+167`,
          and an address-sorted best-fit coalescing huge freelist at `+276` for `need > 196,624 B` with 4 KiB-aligned `alloc_sz >= 200,704 B`, back-carving split for huge blocks,
          64 KiB low-address small/medium cushion below newly grown huge blocks with zero-cushion OOM fallback,
          low-address best-fit smallest-hole front-carving of freed huge holes for small arenas and medium misses (preserving a lone `> 1 MiB` huge hole so alternating large/small framebuffers are not nibbled,
          while carving any `<= 1 MiB` or multi-hole pool with unified O(log rem) slack donation into live freelists), prev/next coalescing,
          cascade `heap_top` tail-shrink with Frontier re-merge (including re-cascading any huge hole ending at `bump_ptr`),
          exact `min_grow` page growth across all tiers with zero speculative overgrow plus `memory.grow` OOM trap, `pion_alloc`/`pion_alloc_uninit`,
          `pion_rc_inc`/`pion_rc_dec`/`pion_rc_dec_slow` with zero-alloc intrusive defer stack and linear-memory `TAG_CHANNEL` ring-buffer teardown, recursive `pion_rc_freeze`/`pion_rc_immortalize`,
          `pion_ptr_alloc`/`pion_ptr_free`, `pion_arr_new`, `pion_cur_tid`, `pion_rt_trim`, and `fflush`) compile to pure Wasm with Section 8 `start` self-initializing `__pion_slab_ctl` when unset,
          cold container/string/bytes/map/strbuf/sync/hash helpers (`compiler/src/core/wasm_rt_ssa.pion`: `Array` grow/copy/truncate/reverse/join/sort, `Map` new/grow/remove/clear/copy,
          `StringBuilder` new/grow/push, `String` from_cstr/cstr_to_str/uint64_to_str/to_int/index_of/contains/trim/split/replace/concat_n, `Bytes` len/get/set/concat/from_ptr/copy_to_ptr/blit,
          `Mutex`/`AtomicInt`/`Channel` non-timeout/`scope`, and FIPS 180-4 `pion_sha256_hex`) are transitively materialized on demand as pure-Wasm QBE SSA (0 bytes when unused),
          and portable `pion_simd_*` (`pion_simd_i8_dot`, `pion_simd_i8_mv`, `pion_simd_f32`) are materialized on demand (`compiler/src/core/wasm_simd.pion`) as Safari 17+ safe standard fixed-width `+simd128` (`v128` = `0x7B`,
          `0xFD` prefix, strictly zero `relaxed-simd`) Wasm bytecode calling `__pion_rtw2_simd_slice` for exact bounds/null/stride parity,
          with `wasm-opt -Oz` passing `--enable-simd` strictly on demand (`wasm_module_uses_simd`) so non-SIMD modules emit 0 `v128` / 0 `0xFD` bytes and remain byte-identical.
          Modules depending only on these internalized primitives emit **zero `pion_rt.*` imports** and instantiate directly via `WebAssembly.instantiate(bytes, {})` without `pion_wasm_rt*.mjs` (modules calling explicit diagnostic/host boundaries such as `pion_panic`/`pion_panic_oob`/`Bytes::new` negative/overflow diagnostics, `pion_world_*`, transcendental `libm`, float formatting, or `pion_chan_recv_timeout` continue importing only those boundaries from `pion_rt`;
          user-defined `extern "C"` symbols retain precedence via `internal_def_set`, user `extern "C"` symbols must not use the compiler-reserved `__pion_rtw2_` prefix,
          and `--profile=alloc`/`rc` continues routing through `pion_rt.*` host hooks except pure-Wasm `pion_sha256_hex` and stack-only `__pion_rtw2_stk_*` header/closure/aggregate helpers). Both `pion_wasm_rt.mjs` and `pion_wasm_rt_web.mjs` continue exporting the full f64/f32 `libm` symbol set (`sqrt`/`sqrtf`,
          `cbrt`/`cbrtf`, `pow`/`powf`, `exp`/`expf`, `log`/`logf`, `log1p`, `sin`/`sinf`, `cos`/`cosf`, `tan`/`tanf`, `atan2`/`atan2f`, `asin`/`asinf`, `acos`/`acosf`, `atan`/`atanf`, `fabs`/`fabsf`,
          `floor`/`floorf`, `ceil`/`ceilf`, `round`/`roundf`, `trunc`/`truncf`, `fmod`) plus `fflush` → `0` and `pion_rt_trim` → no-op,
          explicitly aligning C99 Annex F `pow`/`powf` edge cases (`pow(1, NaN) == 1.0`, `pow(-1, ±Inf) == 1.0`,
          `pow(x, ±0) == 1.0` for both `Double` and `Float`) and C99 `round`/`roundf` tie-away-from-zero semantics (including `0.49999999999999994 -> 0.0`). `Double::to_string()` formats any NaN (positive or negative) canonically as `"nan"` on both Native (`pion_rt.c`) and Wasm32;
          `formatG` / `fmtG` decodes IEEE-754 64-bit bits directly with exact `BigInt` decimal expansion, strict round-half-to-even, and post-rounding `%g` scientific-notation threshold switching (`e10 < -4 || e10 >= prec`), matching Native C locale `snprintf("%.*g", 15..17)` byte-for-byte.
      - **Artifact Panic/Assert Source Path Sanitization**: frontend diagnostics and fix-it `edits` (`pionc check --json`) always preserve original real file paths (`sp.file`). At codegen time (`qbe.pion`, covering both Native and Wasm32), embedded source-file string constants for `panic`, `abort`, `debug_assert`, `unwrap`, division/shift traps and `guard` are component-normalized (`\` → `/`, `.` and internal `..` folded) to POSIX `"<pkg>/<pkg_rel_path>"` (e.g. `pkg_a/src/lib.pion`;
        strict basename for bare non-package files) so compiled artifacts never embed host absolute directories. Package CAS keys are unchanged.
        The fallback of a statically exhaustive `match` carries no source position: on Native each unit emits one cold file-local `$__pion_rtw2_nx_trap` (in the reserved `__pion_rtw2_` namespace, which no `extern "C"` symbol may use, so no external function can take its name) (`$pion_panic("non-exhaustive match", <package>, 0)`, then an unreached `ret`) and every fallback is `call $__pion_rtw2_nx_trap()` + `hlt`;
        on Wasm32 it is a 1-byte `unreachable`.
        A last arm that cannot fail once the earlier arms failed (irrefutable, or completing the variants of a `Bool`, `Option`, `Result` or enum scrutinee with irrefutable payloads, `|` alternatives included) emits neither its test nor a fallback.
     - Artifact modes: `--emit-obj <out.o>`, `--emit-staticlib <out.a>` (archives package + `-fPIC` `c_sources` `.o` via the archiver selected in §6.1 with deterministic archive timestamps — `mtime` zeroed via `ZERO_AR_DATE=1` on Apple `ar`, which preserves input file mode bits and on older Xcode `uid`/`gid`, or `mtime`/`uid`/`gid`/`mode` normalized via `rcsD` on GNU/`llvm-ar`;
       a leading BSD `__.SYMDEF*` index then has every byte outside its referenced NUL-terminated symbol names zeroed, because Apple's cctools `ar`/`ranlib`/`libtool -static` (Xcode 27) pad its name table with uninitialized heap bytes, so identical members always yield a byte-identical archive), `--emit-cdylib <out.so|.dylib>` (`-dynamiclib` on Apple, `-shared -Wl,-Bsymbolic` on Linux/Android ELF so intra-DSO PC-relative references to `DEFAULT`-visibility `pub extern "C"` symbols bind locally while keeping them exported in `.dynsym`;
       `--emit-staticlib` retains `STV_HIDDEN` on internal Pion symbols so hosts linking without `c_fn_ptr` on `DEFAULT` exports can link without `-Wl,-Bsymbolic`), `--emit-asm <out.s>` (skips assembly when no link/object artifact is requested). `pub extern "C" fn` entry points idempotently initialize package and transitive dependency constants on first call.
     - Entry point & init overrides (`pionc build`): `--entry-symbol <name>` renames the generated `$main` wrapper symbol to `$<name>` (retaining `$pion_world_init`, transitive `init_consts`, user `main`, and `$pion_rc_dec`);
       `--no-main` omits the `$main` wrapper entirely (mutually exclusive with `--entry-symbol`);
       `--init-symbol <name>` exports a stable, idempotent, thread-safe C-callable `void <name>(void)` wrapper in the root package that invokes the package's `init_consts` (and that of every package it transitively imports,
       or a no-op `ret` when there are no runtime constants or dependencies) so `--no-main --emit-staticlib` / `--emit-cdylib` / `--target wasm32` hosts never depend on internal mangled `$pion_<prefix>init_consts` names even when the package moves into or out of a `[workspace]`. `--init-symbol` requires a valid C identifier (`[A-Za-z_][A-Za-z0-9_]*`),
       rejects compiler-internal symbols/prefixes (strict superset of QBE's hidden-symbol table and generated guards: `pion_consts_inited`, `pion_none_hdr`, `pion_pkg_`, `pion_const_`, `pion_consts_inited_`,
       `pion_init_consts_`, `pion_init_const_`, `pion_unit_init_`, `pion_fn_`, `pion_m_`, `pion_drop_`, `pion_clo_`, `pion_wrap_`, `pion_dyn_wrap_`, `pion_enum_`, `pion_impl_`, `pion_trait_`, `pion_vtable_`,
       `pion_eq_`, `pion_freeze_`, `pion_ops_`, `pion_vmap_`, `pion_str_`, `pion_cstr_`, `pion_i32_literal_`, `pion_icp_`, `__pion_`) and `libpionrt*.a` runtime symbol namespaces (including `pion_mt_flag`,
       `pion_prof_*`, `pion_cli_*`), rejects collisions with the active entry symbol, any `extern "C"` export or import (including `#wasm_import`) in the root package or any transitive dependency (across normal,
       unit-mode, workspace DAG, and `--profile` builds), and Wasm32 reserved exports (`memory`, `__indirect_function_table`, `__heap_base`, `_start`, `__pion_*`,
       plus `pion_plugin_alloc`/`pion_plugin_free` under `--wasm-plugin`), and is reserved in `qbe_extern_c_syms` and included in CAS keys (`__pion_init_sym__:<name>`, unit-0 `:init:<name>`,
       `|initsym:<name>`). Workspace DAG entry-mode builds (`drv_ws_run_dag_ex`) always tag the package/unit CAS key (`__pion_entry__:main` by default,
       or `__pion_entry__:<name>` / `__pion_entry__:no_main`) so entry `.o`/`.ssa` artifacts never collide with `is_lib_only` library artifacts of the same package (single-package builds have distinct key inputs and only tag non-default overrides).
   - **Native libraries**: `-l <lib>` / `-l<lib>` / `--link <lib>` on `build`/`run`/`test`, plus `[link] libs = [...]` in `pion.toml` (dependencies first, de-duplicated) add `-l<lib>` to the link;
     the list is part of the binary's cache key.
     In `--release` mode, `[link] c_sources` automatically receive `-Os` (`/O1` for `cl.exe` / `clang-cl`, which have no `-Os`) unless `cc_flags` already specifies an `-O*` / `/O*` optimization flag: C glue is built for size, and a package with hot C loops names its level in `[link] cc_flags` (`-O2` / `-O3`).
     Debug builds add no optimization flag (fastest compile, plain frames for ASan).
     Release builds also compile plain C `c_sources` (`.c`, not C++ / ObjC++) without unwind tables, with the runtime's own flags for the target (`scripts/build-runtime.sh`: Linux `-fno-unwind-tables -fno-asynchronous-unwind-tables`, macOS `-fno-asynchronous-unwind-tables`), except on Windows targets (SEH keeps `.pdata` / `.xdata`), with `cl.exe` / `clang-cl`, and when `cc_flags` mention unwind tables or `-fsanitize=`.
     The flag is part of each C object's cache key.
   - **Release backend** (`--release`): the same embedded QBE pipeline (no LLVM, no separate optimizing toolchain) with release-mode IL, stripping `debug_assert`.
   - **Encapsulation, field mutability, enum methods & scoped testing**:
     - Struct fields are immutable by default unless declared `mut`; assigning (`=` / `+=` / etc.) or taking a `mut` argument of a non-`mut` struct field is a type error (`E_TYPE_MISMATCH`).
     - Fields of a `pub struct` remain readable across packages by default;
       prefixing a field with `priv` (e.g. `priv scalar : Bytes`, `priv mut state : Int`) restricts cross-package reads, writes, and direct struct literal construction (`E_PRIVATE_FIELD`) while permitting access inside the defining package.
     - Inherent methods (`pub fn EnumName::method(self : EnumName, ...) -> R`) and trait impl methods are supported on `enum` types via both dot-call (`e.method(...)`) and path-call (`EnumName::method(e, ...)`, whenever the member is not a variant name).
     - `pionc test [--no-deps | --only-pkg]` runs tests only for the target root package (or direct workspace members for a virtual workspace), skipping dependency package tests while still compiling and linking dependencies.
       `--package <name>` / `-p <name>` and `--exclude <name>` may each be repeated to select or subtract workspace packages (unknown package names fail immediately before building). Multiple `pion.toml` package/workspace directories may be passed (`pionc test dir1 dir2 ...`) and are tested in order (deduplicated by normalized path;
       member directories belonging to the same enclosing `[workspace]` coalesce into one workspace load, parallel DAG build, and unified test worker pool;
       mixing manifest directories with bare `.pion` files is rejected).
    - **Dependency aliases (`package = "..."`), canonical package IDs (`canon_id`) & multi-source coexistence**:
      - `[dependencies]` and `[workspace.dependencies]` accept an optional `package = "orig_name"` key (Cargo-style dependency renaming), e.g. `my_json = { package = "json", git = "...", tag = "v1" }`, `my_json = { package = "json", path = "../vendor/json" }`, or `{ workspace = true }` (inheriting the workspace entry's `package`, or aliasing a `[workspace.dependencies]` entry via `my_json = { package = "json", workspace = true }`). `package = "..."` MUST be paired with an explicit source (`path`, `git`, `registry`, or `workspace = true` inheriting one);
        a bare `version` key alone is never a package source.
        After loading the target directory's `pion.toml`, its declared `[package].name` MUST equal the expected original package name (`dep.package` if set, else `dep.name`).
      - **Node identity vs. dependency edge alias**: aliases are strictly edge attributes (`dep_alias -> target_canon_id` in `import_aliases`) and never determine package identity.
        Each package node has a deterministic `source_id` that never embeds host absolute paths:
        - Git dependencies (including relative `path` dependencies inside the same git checkout): `git|<normalized_git_url>|<locked_rev>|<normalized_subdir>|<declared_name>`. Workspace DFS deduplicates by `source_id` (while reusing the read-only `checkouts/<rev>` or `sparse/<rev>` directory), so distinct Git URLs pointing to the same commit remain independent nodes regardless of manifest order.
          Bare repo initialization, batched shallow/full fetch, and isolated `GIT_INDEX_FILE` full (`checkouts/<rev>`) or sparse (`sparse/<rev>`) checkout against `<git_root>/repos-v2/<sha256(url)>.git` (plus read-only reuse of pre-existing legacy `<git_root>/repos/<sha256(url)>.git` full mirrors without mutating them) are serialized across concurrent `pionc` processes by an exclusive kernel file lock hierarchy `<repo>.flock` -> one checkout `.flock` (`checkouts/<rev>.flock` or `sparse/<rev>.flock`, never nested;
          `pion_fs_lock`: `flock` / `LockFileEx`, auto-released on process exit) with double-checked seal and local commit checks under the locks, eliminating parallel cold fetch/checkout races and cross-URL commit-checkout collisions.
        - Standard library dependencies (`{ std = true }`, including the relative `path` dependencies between standard library packages such as `tls` → `../http`): `std|<dir relative to the std root>` (e.g. `std|os`), with no host path, version or content hash, so it is identical across worktrees, installs and toolchain upgrades;
          `tls`'s `http` and an application's own `http = { std = true }` are one node.
          Their relative paths never unify onto root pins.
        - Local `path` dependencies: `path|<rel_locator_from_anchor>|<declared_name>`, where both the anchor root (enclosing `[workspace]` root or standalone root package directory) and target directory are symlink-canonicalized (`pion_fs_canon_path`) before computing `rel_locator`, ensuring real paths and directory symlinks to the same directory yield one `source_id` and one `canon_id`. Paths escaping above the root remain relative `../...` without host prefixes.
          100% cross-worktree CAS HIT applies to pure-Pion relative `path` / remote `git` / `registry` dependencies (`c_sources` keys use Direct Mode compiler header dependencies and content hashes with zero `mtime`, and local `file://` git URLs remain part of `source_id`).
      - **Canonical ID (`canon_id`)**: the standalone/hybrid root package (`rel_locator == "."`) keeps `canon_id = declared_name`;
        every other package (local path dep, workspace member, or git dep) gets `canon_id = declared_name + "__" + sha256(source_id)[0..8]`, independent of aliases, traversal order, or whether another same-named package exists in the graph.
        Consequently: (1) diamond dependencies referencing the same physical source under different aliases resolve to one `canon_id` and share identical exported types;
        (2) same-named packages from different sources get distinct `canon_id`s, zero QBE symbol/CAS collisions, and distinct nominal types;
        (3) adding/removing an unrelated same-named dependency never alters other packages' symbols or CAS keys;
        (4) `extern "C" fn ... { ... }` C export symbol collisions across packages are rejected at compile time with `E_DUPLICATE_C_SYMBOL`.
      - External git-cache packages' unaliased relative `path` dependencies unify lazily onto a unique unaliased root/workspace pin chosen by invocation-independent priority tiers: (1) `[workspace.dependencies]` and workspace member / root package names;
        (2) direct unaliased dependencies of all workspace members (or standalone root package), identical whether invoked at the workspace root or a member directory;
        (3) reachable in-workspace / non-external transitive local `path` dependencies.
        For real git dependencies (`git_origin`), only unaliased git pins matching BOTH the **same canonical git repository identity** (`pkg_git_repo_key`/`drv_git_repo_key`: normalizing trailing `/`,
        optional `.git` suffix, scheme/SSH SCP equivalence, lowercase host, default scheme ports, case-insensitive paths on well-known Git forges, and local `file://` filesystem canonicalization,
        while leaving `source_id` and CAS keys unchanged) AND the **same normalized `subdir`** inside the checkout are eligible — so a same-named package from another git repository,
        a different `subdir` of the same repository (e.g. `vendor/zip` vs `packages/zip`), or a consumer's local workspace member/path package never silently hijacks an external repository's internal `../<dep>` sibling,
        and distinct monorepos sharing a short package name converge independently.
        To develop a package from an external git repository locally, switch all consumed packages from that repository to local `path` dependencies.
        Non-git synthetic external cache paths retain path/git pin fallback.
        `root_pins` stops at external workspace boundaries, never folds explicitly aliased or `{ workspace = true }` dependencies, treats lower tiers as fallback only for names absent from higher tiers, fails closed when eligible candidates within the winning tier disagree on canonical directory or normalized git URL, and canonicalizes symlinked `PION_CACHE_DIR` ancestors on cold caches.
        When a workspace still loads multiple distinct `canon_id`s sharing the same `declared_name` and triggers `E_TYPE_MISMATCH`, the diagnostic `fixit` lists the conflicting sources (`git <url>@<rev> (subdir ...)` / `path <rel>`).
   - **Build defines**: `-D KEY=VALUE` / `-DKEY=VALUE` (repeatable) on `build`/`run`/`test` (for `run`, before the input) set the value `build_define("KEY")` returns (§3.3). `KEY` must match `[A-Za-z_][A-Za-z0-9_]*`, `VALUE` is everything after the first `=` and may be empty;
     a missing `=`, a bad key or one key given twice with different values is `E_INVALID_ARGS` (repeating an identical definition is accepted). Only the keys a package reads, with their values, enter that package's cache keys (§6), so the order of `-D` flags and keys no package reads never cause a rebuild.

---

## 2. Self-Hosting Architecture (Pure Pion, Zero External Compiler Dependency)

`Pion` is 100% self-hosted in pure `.pion` with zero MoonBit or LLVM dependency:

```
bootstrap/
  pionc-seed.ssa.gz        # Architecture-independent QBE SSA Stage 0 seed (gzip -9 -n)
compiler/
  src/
    core/                  # Pure Pion compiler core & native unit tests (*_test.pion)
      lexer.pion
      ast.pion
      parser.pion
      sig.pion             # .pionsig serializer/deserializer
      types.pion           # Type checker + exhaustive match + Send + World capability + `mut` arguments + ResolvedInfo side tables
      verify.pion          # `#verify` static rules (move / borrow / escape / closure / forbidden types)
      llbc.pion            # Pion-LLBC: desugared verification IR of the `#verify` closure (§3.5)
      lean.pion            # functional lowering + Lean 4 emitter of `pionc extract-lean` (§3.5)
      mutarg.pion          # codegen lowering of `mut self` receivers to in-out places
      qbe.pion             # QBE IL emitter (arm64_apple & amd64_sysv)
      *_p<N>.pion          # `sig`/`types`/`wasm`/`qbe.pion` continued: split at `///|` blocks so the parallel build compiles each as its own unit
      cas.pion             # Global CAS hashing & LRU cache manager
      diag.pion            # JSON diagnostics
      query.pion           # Symbol/signature/call-graph/workspace query engine
      fmt.pion             # Deterministic formatter
      manifest.pion        # pion.toml / pion.lock / registry parser
    cli/                   # Pure Pion native CLI driver (main.pion, World + parallel scope/spawn)
```

- **Stage 0 (`pionc0`)**: Decompress `bootstrap/pionc-seed.ssa.gz` and compile it with the embedded C11 `qbe` + `runtime/libpionrt.a` + system `cc` → `out/pionc0` (requires only a C11 compiler;
  works natively on macOS ARM64, Linux x86_64, and Linux ARM64).
- **Stage 1 (`pionc1`)**: `pionc0 build` compiles `src/core` + `src/cli` → `out/pionc1`.
- **Stage 2 (`pionc2`)**: `pionc1 build` compiles `src/core` + `src/cli` → `out/pionc2` (using `Pion`'s own native multithreaded package compilation).
- **Fixed-Point Proof**: QBE IL & assembly emitted by `pionc1` vs `pionc2` for `pionc` itself MUST be **bit-for-bit identical** (SHA-256 match). On Linux x86_64 and Linux ARM64, fixed-point stages (`Stage 3 == Stage 4`, or `Stage 4 == Stage 5` across a seed transition) are likewise bit-for-bit identical across `.ssa`, `.s`, and direct `qbe --obj` ELF64 `.o` (zero `as`).

---

## 3. Core Language Grammar

### 3.1 Lexical Elements
- Shebang: an optional Unix shebang `#!...` starting at byte offset `0` on line 1 (when the 3rd byte is not `[`, so `#![verify]` inner attributes at line 1 remain untouched) is ignored up to the first `\n`, preserving 1-based line numbers;
  `pionc fmt` preserves it verbatim at line 1.
- Comments: `// line comment` (including `///|` block separators ignored as comments).
- Identifiers: `[a-zA-Z_][a-zA-Z0-9_]*`
- Literals:
  - `Int`: decimal `42`, hex `0xFF`, negative `-1`
  - `Int64`: `42L`, `0xFFL`
  - `UInt`: unsigned 32-bit `42U`, `0xFFFF_FFFFU` (and unsuffixed integer literals when expected type is `UInt`)
  - `UInt64`: unsigned 64-bit `42UL`, `0xFFFF_FFFF_FFFF_FFFFUL` (and unsuffixed integer literals when expected type is `UInt64`)
  - An integer literal fits its type (`E_INT_LITERAL_RANGE` otherwise, read from its text, so a value beyond 64 bits is caught too), wherever it is written (an expression, an argument, an array element, a constant, a pattern).
    A literal under a unary `-` is the negative of its value, decimal or hex.
    In an expression that is a unary `-` applied directly to the literal, whatever the spacing or parentheses (`-2147483648`, `- 2147483648` and `-(2147483648)` are the `Int` minimum;
    in `x - 2147483648` the literal is positive);
    in a pattern it is the `-` the pattern's syntax allows before the literal token, whatever the spacing (§3.2 `match`).
    A decimal literal, and a hex literal under a `-`, lies within the type's range (`Int8` `-128..127`, `Int` `-2147483648..2147483647`, `UInt` `0..4294967295`, `Int64` / `UInt64` likewise):
    `-0x1` is the `Int` `-1`, `-0x80000000` the `Int` minimum and `-0xFFFFFFFF` is refused, and an unsigned literal cannot be negative unless it is zero (`-1U` and `-0x1U` are refused, the bit pattern is `0xFFFFFFFFU`;
    `-0U` and `-0x0U` are `0`).
    A hex literal without a `-` is a bit pattern whose digits (leading zeros aside) fit the type's width (`0xFFFFFFFF` is the `Int` `-1`, `0x100000000` is refused).
    A decimal `Int` literal in `2147483648..4294967295` gets a machine edit to the hex literal of the same 32-bit pattern (`2166136261` → `0x811C9DC5`).
  - `Double`: `3.14`, scientific notation `1e-9`, `1.5E+3`
  - `Float` (alias `Float32`): IEEE-754 32-bit single-precision `1.5f`, `0.0f` (unsuffixed floating literals such as `1.0` or `-2.5` infer `Float` directly in `Float` expected-type contexts—`let : Float`, `Float` parameters/fields/returns—emitting 32-bit `s_<lit>` directly;
    non-literal `Double` values never implicitly convert to `Float` and require explicit `.to_float()`;
    QBE `s`, C ABI `float`)
  - Float-to-integer conversions (`Double`/`Float` `.to_int()`, `.to_int64()`, `.to_int8()`, and `as Int`/`Int64`/`UInt`/`UInt64`/`Byte`/`Int8`) use cross-platform bit-identical IEEE-754 saturating truncation toward zero across `arm64`, `amd64`, and `wasm32`: `NaN -> 0`, values `>= MAX -> MAX`, values `<= MIN -> MIN` (unsigned: `NaN` or `<= 0.0 -> 0`, `>= 2^32`/`2^64 -> MAX`);
    `Byte`/`Int8` narrow from saturated `Int` (`& 0xFF` / sign-extended low 8 bits). ARM64 uses hardware `fcvtzs`/`fcvtzu`, Wasm32 uses non-trapping `0xFC` `trunc_sat_*` (never traps), and x86_64 emits inline range/NaN saturation guards.
  - Directed floating-point rounding (`Double`/`Float` `.floor()`, `.ceil()`, `.trunc()` and `math_floor`, `math_ceil`, `math_trunc`) lowers to target-independent QBE SSA ops (`floor`, `ceil`, `trunc`) with zero `libm` PLT calls and IEEE-754 bit-exact signed-zero (`-0.0`), subnormal, large-integer, and `±Inf` semantics across all targets without raising `FE_INVALID` on finite or `±Inf` inputs.
    On native targets (`arm64*`, `amd64*`, `rv64`) and during QBE compile-time constant folding (`fold.c`), `NaN` inputs preserve sign and payload while setting the IEEE-754 quiet bit (`0x00400000` for `Float`, `0x0008000000000000` for `Double`). On `wasm32`, Pion emits 1-byte WebAssembly `f32`/`f64.{floor,ceil,trunc}` instructions (`0x8E`/`0x9C`, `0x8D`/`0x9B`, `0x8F`/`0x9D`), whose WebAssembly engine execution follows WebAssembly Core Spec `aux-nans` (returning a quiet `NaN` with engine-defined sign/payload;
    note that external post-link `wasm-opt` builds linked against Linux glibc may preserve an unquietened signaling `NaN` bit pattern when constant-folding a compile-time `sNaN` operand — set `PION_NO_WASM_OPT=1` if strict quietening on constant-folded Wasm `sNaN` values is required). Backend lowerings: single-instruction ARMv8.0 `frintm`/`frintp`/`frintz` on `arm64*`;
    baseline-SSE2 fast/slow lowering on `amd64*` (inlined up to 8 sites per function, calling a compiler-private TU-local helper beyond 8 sites via unindexed ELF/COFF private symbols in `--obj` and assembler-private numeric local labels in `.s` to keep compile time and code size O(N) with zero C/FFI symbol collision);
    branchless inline lowering on `rv64`;
    and 1-byte `f32`/`f64.{floor,ceil,trunc}` instructions on `wasm32`.
  - `Bool`: `true`, `false`
  - `Byte`: `b'a'`, `b'\n'`, `b'\x00'` (unsigned 8-bit `0..255`)
 - `Int8`: signed 8-bit integer `-128..127` (contextual inference from integer literals such as `-128`, `0`, `127`;
   sign-extended in QBE `l`, C ABI `w`;
   two's-complement wrapping arithmetic, signed comparisons, arithmetic `>>`, methods `to_int`/`to_int64`/`to_uint`/`to_uint64`/`to_byte`/`to_float`/`to_double`/`to_string`/`abs`/`min`/`max`/`clamp`;
   inverse `.to_int8()` on all numeric types and `Byte`)
  - `Char`: `'a'`, `'\n'`, `'\x41'`, `'\u{0C}'`, `'\u{4E2D}'` (`\u{H...}`: 1–6 hex digits, Unicode scalar `0x0..=0x10FFFF` excluding surrogates `0xD800..=0xDFFF`)
  - `String`: UTF-8 bytes (`length()` / `code_unit_at` count bytes);
    `"..."` holds any UTF-8 text kept byte-for-byte, with escapes `\n`, `\r`, `\t`, `\\`, `\"`, `\0`, `\xHH` (exactly the one byte `0xHH`;
    `\x80`..`\xFF` may make the value non-UTF-8), and `\u{H...}` (1–6 hex digits encoded as standard UTF-8 for Unicode scalars `0x0..=0x10FFFF` excluding surrogates);
    the two never alias each other or literal text — `"\u{E0A9}"` and a literal `U+E0A9` are the 3 bytes `EE 82 A9`, `"\xA9"` is the 1 byte `A9`, and every Private Use scalar keeps its UTF-8 bytes;
    `"..."`, `'...'` and `b'...'` literals never span a physical line — a `\` directly before a newline does not escape it, the literal is reported as unterminated and lexing resumes on the next line (use `\n` or `#|` raw strings);
    string interpolation `"...\{expr}..."` supporting `String`, `StrView`, `Int`, `Int64`, `UInt`, `UInt64`, `Int8`, `Double`, `Float`, `Bool`, `Char` (plain strings without `\{` remain zero-allocation `.rodata` immortal strings). `String::trim()` trims ASCII whitespace (`' '`, `'\t'`, `'\n'`, `'\r'`);
    optional 1-arg `String::trim([chars=]` / `chars~` / positional `chars : String`) trims any UTF-8 codepoint present in `chars` from both ends (malformed UTF-8 bytes are stepped as 1-byte units;
    empty `chars` is a no-op). `String::split(sep)` returns the byte-exact pieces between non-overlapping left-to-right matches of `sep` (`"".split(",") == [""]`);
    an empty `sep` splits into one piece per UTF-8 scalar (Go `strings.Split(s, "")`, `"".split("") == []`), and a byte that does not start a well-formed scalar (Unicode Table 3-7: truncated sequence, bad continuation, overlong, surrogate `ED A0..BF`, above `U+10FFFF`, or lead byte `80..C1`/`F5..FF`) is its own 1-byte piece, identically on Native, pure Wasm32 and the Node/Web host runtimes.
  - `StrView` (`Send`, `==`/`!=`, string-interpolable), `BytesView` (`!Send`, `==`/`!=`), `ImmBytes` (`Send`, `==`/`!=`), & `ImmBytesView` (`Send`,
    `==`/`!=`): zero-copy 24-byte RC slice views (`{ owner, ptr, len }`) over `String` (`as_view()`, `view(start, end)`), `Bytes` (`as_view()`, `view(start, end)`), and `ImmBytes` (`as_view()`,
    `view(start, end)`, with `#into` `ImmBytes -> ImmBytesView`). `subview(start, end)` and `StrView::trim([chars])` (0-arg ASCII whitespace,
    or 1-arg positional / `chars=` / `chars~` UTF-8 codepoint trim matching `String::trim(chars)`) share the original `owner` with zero byte copy (strict `0 <= start <= end <= len` bounds checks). `StrView` provides `length`,
    `is_empty`, `code_unit_at`/`v[i]`, `subview`, `trim`, `starts_with`, `ends_with`, `eq_str`, `index_of_byte`, `to_double`, `to_string`;
    `BytesView` provides `length`, `is_empty`, `bv[i]`, `read_i8`, `read_u8`, `read_i16_le`/`read_i16_be`, `read_u16_le`/`read_u16_be`, `read_i32_le`/`read_i32_be`, `read_u32_le`/`read_u32_be`, `read_i64_le`/`read_i64_be`, `read_u64_le`/`read_u64_be`, `read_f32_le`/`read_f32_be`, `read_f64_le`/`read_f64_be`, `blit_to(dst, src_off, dst_off, len)`, `subview`, `to_bytes`, `to_string` (all binary reads are overflow-safe bounds-checked;
    a wide read's check is one branch, out of range iff the sign bit of `idx | (len - w) | (len - w - idx)` is set, and on Native a big-endian read is one QBE `bswap` (`w` / `l`: amd64 `bswap`, ARM64 `rev`, RV64 a SWAR sequence) after the load, while Wasm32 keeps a shift / mask swap;
    `Bytes` provides the same `read_*` family plus `is_empty()`, `to_imm() -> ImmBytes`, `take_imm() -> ImmBytes`, `blit_to(dst, src_off, dst_off, len)`, `copy_from_string(dst_off, s, src_off, len)`,
    and `copy_from_fixed_array(dst_off, src, src_off, len)` with `memmove` overlap safety and read-only `mmap` write trapping). Only `Bytes` provides a matching `write_*` for every `read_*`, with `(offset : Int, value : T) -> Unit` where `T` is the read result type.
    Writes store the low bits for narrow integers and preserve floating-point bit patterns.
    Native and Wasm32 inline the stores with no added runtime code, checking the full byte range for overflow and bounds before trapping on read-only `mmap` buffers.
    `ImmBytes` reuses the `PionBytes` layout as a deeply immutable `Send` byte buffer: construct via `ImmBytes::new()`,
    `ImmBytes::from_string(s)`, `ImmBytes::from_bytes(b)` / `b.to_imm()` (O(1) zero-copy `pion_rc_inc` when `b` comes from `fs_mmap_ro`, single copy otherwise),
    `b.take_imm()` (deterministic receiver reset to `len = 0` and an O(1) buffer steal when uniquely owned and not heavily over-allocated;
    on the native runtime the steal also needs a separate `pion_bytes_drop` buffer (a `Bytes` longer than 464 bytes, or one stolen from a uniquely owned `StringBuilder`), so an inline `Bytes` of at most 464 bytes is copied once instead;
    traps with read-only mmap error on `fs_mmap_ro` `Bytes` — use `to_imm()` for O(1) zero-copy mmap), or `sb.take_imm_bytes()` (O(1) buffer steal from `StringBuilder` via `pion_strbuf_take_bytes`);
    provides read-only `b[i]`, `length`, `is_empty`, `copy` (O(1) RC retain), `slice`, `concat`, `read_*`, `blit_to`, `as_view`, `view`, `to_bytes` (independent mutable copy), `to_string`, and is accepted directly by read-only consumers `fs_write_bytes`, `fs_write_atomic_bytes`, `StringBuilder::write_bytes`, `bytes_copy_to_ptr`, `simd_dot_i8_bytes`, `simd_matvec_i8_bytes_f32`, `simd_find_byte_bytes`, `simd_find_any2_bytes`, `simd_find_any3_bytes`, `simd_find_any4_bytes`, `simd_find_ascii_special2_bytes`, and `simd_find_bytes`;
    all in-place mutation (`b[i] = v`, `b[i] += v`, `set`, `copy_from_string`, writable `bytes_data_ptr`) is rejected at compile time.
    `ImmBytesView` mirrors `BytesView` plus `to_imm_bytes() -> ImmBytes` and deep-freezes its `ImmBytes` owner across threads.
  - Library-mode OS primitives (no `World` required;
    usable from `--emit-staticlib --no-main`): `fs_mmap_ro(path : String) -> Result[Bytes, String]` (read-only `mmap` backed `Bytes` with `cap = -len` and `munmap` destructor;
    mutation traps, `to_imm()` is O(1) zero-copy), `clock_monotonic_us() -> Int64`, and `fs_write_atomic_bytes(path : String, data : Bytes | ImmBytes) -> Result[Unit, String]` (same-directory temp file + `fsync` + atomic `rename`).
  - Multi-line raw string literals: `#|...` — consecutive lines prefixed with `#|` (separated by `\n` and optional leading spaces/tabs, stripping `\r` in `\r\n`) are joined with `\n` verbatim without escape or interpolation processing (UTF-8 preserved byte-for-byte;
    `#derive(...)` attributes remain unaffected).
- Keywords: `fn`, `pub`, `struct`, `enum`, `let`, `mut`, `if`, `else`, `match`, `while`, `for`, `in`, `break`, `continue`, `return`, `true`, `false`, `as`, `val`, `move`, `scope`, `spawn`, `debug_assert`, `type`, `import` (and contextual top-level `test` / `bench` and `use` after `pub` (`pub use`, §3.2), plus the contextual statement keyword `bench_loop`, valid only directly inside a `bench` block;
  existing identifiers and functions named `bench` / `bench_loop` keep working).

### 3.2 Top-Level Declarations
```
import "pkg_name" [as alias]
pub use alias::Symbol [as ExportName]   // explicit single-symbol re-export (see below)

[pub] [val] struct Name[T1, T2] {
  [mut] field1 : Type1
  field2 : Type2
}

[pub] enum Name[T1, T2] {
  Variant0
  Variant1(Type1, Type2)
}

[pub] fn name[T1](p1 : Type1, w~ : Type2 = default_expr, opt? : Type3, into s : StrView) -> RetType {
  ...
}
// Named, optional default & `into` parameters (zero-ABI-overhead, resolved at call sites):
// - `w~ : T` or `w~ : T = def` (labeled parameter, optional default)
// - `opt? : T` (optional parameter, bound as `Option[T]` inside body, defaults to `None`)
// - `p : T = def` (positional parameter with default, also passable by name)
// - `into p : T` / `into w~ : T = def` / `into opt? : T` (contextual keyword: opt-in single-hop `#into` conversion at call sites; cannot combine with `mut`, forbidden on `extern "C" fn` and closures)
// - Call sites: `f(w=10.0)` / `f(w~)` (punned) / `f(opt=val)` (auto-wrapped in `Some`, converting `val` first when `into opt?`) / `f(opt?=opt_val)` (Option forwarding) / `x |> f(w=10.0)`
// - Default expression lexical hygiene: each `default_expr` is type-checked and evaluated in its defining package's scope with only earlier parameters `0 .. p - 1` of the same function in scope (never captures call-site locals or later parameters; types and visibility resolve against the defining package, while the callee's own generic type parameters remain in scope and are substituted per call site). Top-level `return`, `?`, `break`, and `continue` are forbidden inside `default_expr` (closures nested inside `default_expr` may still use `return`/`?` for themselves). Bare calls `f(...)` invoke a local/parameter only when its static type is a function type (`TFn`); non-function locals and unconstrained generic type-parameter values (`T`) always fall back to the package-level function `fn f(...)` consistently in both function bodies and `default_expr`.

#into [pub] fn Target::from_xxx[T...](v : Src) -> Target { ... }
#into [pub] fn Src::to_xxx[T...](self : Src) -> Target { ... }

[pub] fn TypeName::method(self : TypeName, p1 : Type1) -> RetType {
  ...
}
// `TypeName` must be a `struct` or `enum` declared in the current package, or a built-in type;
// declaring `fn pkg::name(...)` on an imported package alias, a `trait`, or an undeclared identifier
// is a compile-time error (`E_TYPE_MISMATCH`).

[#verify | #verify_opaque] [pub] fn name(mut p1 : Type1, p2 : Type2) -> RetType { ... }
// `mut p : T` (also `mut self : Self`/`mut self : T`): second-class in-out parameter (§3.4);
// call sites pass `mut <place>`: `f(mut x)`, `f(mut s.field)`, `f(mut arr[i])`.

#verify impl Name for TypeName { ... }   // every method #verify unless it is #verify_opaque
#![verify]                               // file-level: lowering of `[verify] enabled = true` (§6)
#![no_io]                                // file-level (alias `#![render_thread]`): every fn / method / impl method #no_io; lowering of `[no_io] enabled = true` (§6)

[pub] extern "C" fn name(p1 : Type1, [..., v1 : VarType1, ...]) -> RetType [= "c_symbol"] [{ ... }]

[pub] trait Name {
  method(self : Self, p1 : Type1) -> RetType
  fn static_method(p1 : Type1) -> Self       // no `self`: called as `T::static_method(...)` / `Type::static_method(...)`
  fn labeled(self : Self, w~ : Int, opt? : String) -> RetType   // labels and `?`: declared here; no defaults
}

impl Name for TypeName {
  fn method(self : TypeName, p1 : Type1) -> RetType { ... }
  fn labeled(self : TypeName, w~ : Int, opt? : String) -> RetType { ... }   // same labels / `?`
}

[pub] let CONST_NAME : Type = expr
// Top-level `let` bindings in a package are initialized once in deterministic
// package-level topological order (dependencies before dependents, ties broken
// stably by file order then declaration order) across all compilation modes
// (single-package, multi-package, per-unit incremental CAS, test, and wasm32).
// Across packages, a package's `init_consts` (and the `main` / `--init-symbol`
// entry) first calls the `init_consts` of every package reachable from it through
// `import` edges (its files' imports, theirs, and so on; `pub use` re-exports
// import their source), in the canonical lexicographically-smallest Kahn
// topological order by package name over production `[dependencies]` edges only
// (independent of workspace root, `[workspace].members` order, `[dependencies]`
// order, or `[dev-dependencies]`). A declared dependency that no such chain
// reaches is never initialized: nothing references its code or constants, so the
// linker drops them.
// A reachable package that initializes no constant of its own at run time
// (every non-`#thread_local` binding is a scalar or `String` literal or a literal
// `ImmArray` / `ImmBytes` table, below) is not called either: its `init_consts`
// would only call those of the packages it imports, which are called directly,
// in the same order. It still exports `init_consts` for its own `extern "C"`
// bodies and `--init-symbol`; unreferenced, the linker drops it.
// A binding whose initializer is a literal table is static immortal data instead
// of init code: `ImmArray` (`[...]`, `[...].to_imm()`, `ImmArray::new()`,
// `ImmArray::from_array([...])`), `FixedArray` (`[...]`,
// `FixedArray::from_array([...])`; kept writable, except that public
// `FixedArray[String]` and, on native targets, any private mutable
// `FixedArray` (§1) stay runtime-initialized) of scalar or `String`
// literal elements (also `Double::from_bits(<lit>)`, `Float::from_bits(<lit>)` /
// `Float32::from_bits(<lit>)`, `(<lit>).to_byte()`), and
// `ImmBytes::from_string("...")`. Such a table is linked only
// when a function that reads it is (`--gc-sections`, `-dead_strip`, `/OPT:REF`,
// Wasm32 reachability).
// Native public scalar `FixedArray` tables exist before the switch to MT,
// so their slots start with the ownership flag set (§4.2).
// Dependencies are computed by a sound conservative static dependency analysis
// over same-package top-level `let` references, direct function/method call
// graphs, and tracked local/struct-field/container-wrapped callbacks,
// higher-order parameters, and helper-mutated container/`mut`/method-receiver
// parameters (recursive functions are not initialization cycles; closure
// creation, non-escaping local wrapper bindings such as `let x = Some(f)`, and
// storing callbacks into a local container or `mut` variable via a helper such
// as `arr.push(g)`/`m.set(k, g)`/`dst = g` do not execute the callback body
// until that slot or receiver is actually invoked, while call-site parameter
// substitution keeps distinct callers' container/`mut` slots isolated;
// callbacks that escape via return values/arguments/fields or are grouped
// inside the same enum/container/struct constant are conservatively
// over-approximated as reachable whenever the escaping call runs or any
// unpacked payload or projected field of that constant is invoked, including
// through the parameter or method receiver it is passed as and the element of a
// `for` loop over it; `dyn`/FFI/cross-package callbacks follow source order). Cycles in
// this static dependency graph are rejected at type-check time with
// `E_CONST_CYCLE` naming the full cycle chain, and cold/hot incremental CAS
// builds always agree on initialization order and cycle diagnostics (the
// untyped incremental pre-check falls back to the full type-checked analysis
// whenever any `call?:`/`mth?:`/`ctor?:` ambiguity could affect the plan). The
// computed initialization plan and per-function constant read summaries are
// hashed into the package unit CAS key (`sigs_hash`) so editing a helper's
// constant reads invalidates cached `init_all` units.

#thread_local
[pub] let NAME : Type = expr   // per-thread, lazily initialized (see below)

test "test name" {
  ...
}

bench "bench name" {
  <setup>          // optional, untimed
  bench_loop {
    <timed body>   // the last non-`Unit` expression is wrapped in `black_box(...)`
  }
  <teardown>       // optional, untimed
}
```
- Optional trailing commas and optional semicolons (newline-terminated statements, matching MoonBit).
- Attributes `#verify` / `#[verify]` and `#verify_opaque` / `#[verify_opaque]` apply to `fn`s, methods, `impl` methods and (`#verify` only) whole `impl` blocks;
  they combine with `#no_io` and `#derive(Eq)` (§3.4).
- **Attributes fail closed**: the only declaration attributes are `#derive(...)`, `#no_io`, `#render_thread`, `#any_thread`, `#into`, `#verify`, `#verify_opaque`, `#wasm_import(...)` and `#thread_local` (each also as `#[...]`), and the only file-level inner attributes are `#![no_io]`, `#![render_thread]` and `#![verify]` (also written `#!no_io`, `#!render_thread`, `#!verify`).
  `#any_thread` / `#[any_thread]` is only allowed on bodied `extern "C" fn` declarations (`#![any_thread]`, `#any_thread(...)`, bodyless `extern "C" fn` imports, `pub use`, `import`, end of file, methods, and any other declaration are `E_PARSE`).
  An attribute the compiler would not apply is never ignored: an unknown name without brackets (`#foo`, `#foo(...)`, `#!foo`, `#!foo(...)`;
  with a did-you-mean hint for a near miss such as `#thread_locl`), a `#` or `#!` without a name, arguments on an attribute that takes none (`#verify(...)`, `#no_io(...)`, ...), a bare `#derive`, and the inner form of a declaration-only attribute (`#!into`, `#!derive(...)`, `#!verify_opaque`, `#![wasm_import(...)]`, `#![thread_local]`) are `E_PARSE` (the `(...)` argument list is consumed so no follow-on errors are reported);
  an unknown Rust-style `#[foo]` / `#![foo]` is `E_HABIT_RUST_ATTR` (§5). This holds at the top level, before `impl` blocks and on `impl` methods;
  a `#` anywhere else (struct fields, enum variants, trait method signatures, statements) is an ordinary parse error.
  A line-1 `#!...` shebang (§3.1) is not an attribute.
  `#derive(...)` takes only `Eq`, `Json` and `Show` (also comma-separated, also `#[derive(...)]`): any other name is `E_DERIVE_UNKNOWN` (a did-you-mean hint for a near miss such as `#derive(Jsn)`;
  a name that adds nothing, `Clone` / `Copy` / `Debug` — `Debug` is written out of habit and nothing reads it unless the type is formatted, which is `Show` — or one meaning a derive the list already has, carries a fix-it saying to remove it (compilers before this diagnostic ignored it, so removing it keeps the program's behaviour) and no edit, since in some layouts a removal glues the tokens around it (`true#derive(Clone)pub struct`);
  the derive name a name most likely means, within edit distance 2 when only one is that close or a habit name with one Pion meaning, `PartialEq` for `Eq`, `Display` for `Show`, `Serialize` / `Deserialize` / `ToJson` / `FromJson` for `Json`, carries a `"maybe"` edit writing it — a guess can be wrong (`Neq`), and the derive it writes can fail to compile where the name was ignored (a field type without `Eq`, a hand-written `impl Eq`, a provider package to import);
  that edit is given only for an attribute written on one line as `#derive(` or `#[derive(`, names, commas and blanks, `)` (and `]`), with no stray `)`, `]` or `,` after it;
  any other layout (across lines, a comment inside, unclosed) keeps the diagnostic with no edit;
  any other name keeps no edit and the fix-it lists the derives there are), and `#derive(...)` (`Eq` included) on anything but a `struct` / `enum` is `E_DERIVE_UNKNOWN` too — unknown derive names, and `#derive(Eq)` above a function, `let` or `impl`, used to be ignored silently (behaviour change). The only attribute a struct field or an enum variant takes is `#json(...)` (see **Derives** below).
- **`#thread_local let`**: `#thread_local` (or `#[thread_local]`) above a top-level `[pub] let` gives every OS thread its own binding.
  The initializer runs lazily, on the thread's first read (not at package init and never itself in the constant init order), at most once per thread.
  A read is a call of the initializer for ordering: a top-level `let` that reads the binding, directly or through functions, is initialized after everything the initializer reads, and `let A = TL` with `TL`'s initializer reading `A` is `E_CONST_CYCLE`;
  bindings that only reach each other are left to the runtime check: a read of the binding from inside its own initializer (directly or through calls) panics with `#thread_local reentry`. Reads return the calling thread's value: the slot holds it until the thread exits (after every Pion frame of the thread returned) and the binding never rebinds, so a read borrows it with no RC traffic, like a parameter;
  only an ownership transfer (returning it, storing it in a struct / enum / tuple / container / closure environment, a `let mut` binding, sending it to another thread) retains it.
  Within a function a read whose earlier read dominates it (an enclosing statement sequence already read the binding) reuses that value instead of calling the getter again;
  a read on a conditional path (`if` branch, `match` arm, loop body) never serves reads after that path, so initialization stays on demand.
  `mut` fields, `Array`/`Map` contents etc. are mutated in place, the binding itself is not assignable.
  Exactly one attribute on a top-level `let` (`#![thread_local]`, `#thread_local(...)`, a duplicate, end of file, any other declaration or a method are `E_PARSE`;
  it does not combine with any other declaration attribute such as `#verify`, `#verify_opaque`, `#no_io` / `#render_thread`, `#any_thread`, `#derive`, `#into` or `#wasm_import`, while a file-level `#![no_io]` still applies to it). A pure Wasm32 initializer that reads one is never dropped as dead code.
  - **Types and threads**: any type is allowed, including `!Send` values and `Strong[T]` / `Weak[T]` (§3.3: they never cross a thread). A `spawn` body may read the binding — it touches only the worker's own copy, so it is not a mutable shared global (`E_NOT_SEND`) — unless the initializer itself reads or calls into shared mutable top-level state, which is reported as for any other mutable global;
    values read from it are ordinary `!Send` locals, so capturing one in a `spawn` closure is still `E_NOT_SEND`. A worker's objects are never frozen or immortalized: they keep owner-thread (non-atomic) RC.
  - **Restrictions**: reading the binding in a `#verify` function is `E_VERIFY_UNSUPPORTED` (and `pionc extract-lean` rejects one reached through a constant with `E_EXTRACT_UNSUPPORTED`);
    it cannot be a `match` constant pattern (`E_TYPE_MISMATCH`: bind it and compare in a guard). It is never folded as a scalar constant, never inlined across packages, and its `.pionsig` line is `#thread_local const NAME: Type`;
    `.pionstub` keeps `#thread_local` and the type with a `panic()` body (the initializer never leaves its package). `pub use` re-exports resolve to the defining package's binding.
  - **Native lifetime**: values live in a per-thread slot table of the runtime (`pion_tl_get`, §4.2). On thread exit the runtime first releases the thread's `#thread_local` objects (while the thread's slab is still live), then drains the slab;
    any `#thread_local` read during that teardown panics.
    The main thread's values live until process exit (its exit hook does not run on `exit`).
    The first thread to use `#thread_local` in single-threaded mode claims the single-threaded owner identity (tid 1, main slab).
    While that claim stands, another thread that uses `#thread_local` or calls `pion_enter_mt` takes its own tid, borrowing tid 1 only to freeze the deferred roots on the switch to multi-threaded mode.
    If the runtime is still single-threaded after the exit hook drains the slab, the hook clears the exiting owner's tid and releases the claim for a subsequent handoff (§4.2).
    Later host destructors cannot rely on the old identity.
    Once multi-threaded mode begins, thread exit never makes tid 1 available again.
  - **Wasm32**: one thread, so each binding is a static slot (`<sym>_state`, `<sym>_val`) with the same lazy initialization and recursive-init panic (through the standard `pion_panic` import);
    `spawn` workers run on that thread and therefore share it.
- `pub` marks items exported in `.pionsig` and accessible from downstream packages via `alias::symbol`. Referencing a non-`pub` symbol from an imported package is a compile-time error (`E_PRIVATE_SYMBOL`).
- **Re-exports (`pub use alias::Symbol [as ExportName]`)**: a package may re-export one `pub` top-level symbol (`fn` / `extern fn`, `struct`, `enum`, `trait`, top-level `let`) of a package that the same file imports, under `ExportName` (default: `Symbol`). `use` is a contextual keyword (only `use <ident>` at the top level, after `pub`;
  `use` stays a valid identifier everywhere else).
  - **One explicit symbol per declaration**: glob re-exports (`pub use pkg::*`), nested paths (`pub use pkg::Type::method`), a bare `use pkg::Symbol` (no `pub`) and attributes (`#no_io`, `#verify`, ...) on a `pub use` are parse errors (`E_PARSE`). Methods, variants, fields and `impl`s are never re-exported separately: they belong to the re-exported type.
  - **Checks** (reported in the re-exporting package): the alias must be imported by the same file (`E_UNKNOWN_PACKAGE`);
    the symbol must exist (`E_TYPE_MISMATCH`, "has no top-level symbol") and be `pub` (`E_PRIVATE_SYMBOL` with a `pub ` edit);
    `ExportName` must not clash with a top-level declaration of the package or another re-export (`E_DUP_DEF`).
  - **Visibility is the target's**: a re-exported struct keeps its `priv` fields (`facade::S::{ ... }` / `{ ..base }` outside the defining package is `E_PRIVATE_FIELD`);
    diagnostics and `pionc query analyze` never show the internal `@canon:` marker.
  - **One-directional**: the re-export is visible only to downstream packages (`b::ExportName`); inside the re-exporting package the symbol is still written `a::Symbol`.
  - **Canonical resolution, nominal identity**: a re-export resolves once to its canonical target (defining package, original name, kind);
    re-exporting a re-export copies the already-canonical target, so chains `a::X` → `b::Y` → `c::Z` collapse to `a::X` (package imports form a DAG,
    so a chain cannot cycle). A downstream package needs only `import "b"` (no `import "a"`) and every use of `b::Y` — types (`b::Y`, `b::Box[Int]`, `dyn b::Trait`),
    struct literals and spreads (`b::Y::{ ..base }`), static methods and `#into` converters (`b::Y::new(...)`), enum constructors and patterns (`b::E::Case(v)`, `.Case`),
    functions and function values (`b::f(...)`, `let g = b::f`, generics, named/default/optional/`into` parameters, `#no_io` / `#verify` attributes), constants (`b::MAX`),
    trait bounds and impls (`T : b::Trait`, `impl b::Trait for Local`) — is exactly the canonical symbol: values pass between `b::Y` and `a::X` without conversion,
    and codegen (native and `wasm32`) calls the original symbol with no wrapper and no runtime or binary-size cost.
  - **Tooling**: `.pionsig` records `use <imported package path>::Symbol as ExportName` lines (kind `use`;
    the path, not the file-local alias, so retargeting an import changes the signature;
    older `.pionsig` files without them still parse) and `.pionstub` replays the `pub use` lines through one dedicated `import "<path>" as __pion_rx_<k>` per package (files of one package may bind one alias to different packages), so separate compilation and CAS-restored stubs resolve re-exports exactly like source;
    `pionc query defs` / `pionc doc` list them as kind `use`;
    `pionc lint` counts `pub use alias::...` as a use of `import "alias"` (`L_UNUSED_IMPORT`);
    `pionc fmt` keeps `pub use alias::Symbol [as ExportName]` on one line.
- `val struct` asserts at compile time that the struct has zero `mut` fields and every field is `Send`,
  detaching the type from heap-pointer identity: pure-scalar `val struct`s (and pure-scalar tuples) whose naturally-aligned packed size fits in `1..=8` bytes are unboxed into a single canonical zero-padded 64-bit `l` register (`0` heap allocations,
  `0` RC traffic, compact `1 B`/`4 B`/`8 B` array storage per §4.1 `Array`, and bitwise value identity under `physical_equal`),
  while larger eligible `val struct`s opt into flat inline array storage (`Array[S]` / `FixedArray[S]` / `ImmArray[S]`) when they satisfy the field and RC limits in §4.1 `Array`. Plain `struct` (without `val`) is always a heap reference object stored by pointer in arrays,
  preserving `physical_equal` object identity regardless of field count or `mut` fields.
- `test "name" { ... }` blocks are type-checked by `pionc check` (those in `*_test.pion` files with `--include-tests`, §5.1), omitted (0 bytes) by `pionc build`, and compiled by `pionc test [--release|--dev] [--json] [--filter <substr>]... [--allow-empty] <path>` (active `debug_assert` by default / `--dev`;
  release IL, native RC fast-path inlining, `-Os` on `c_sources` without their own `-O*`, and 0-byte `debug_assert` stripping under `--release`).
- **`World` in `test` / `bench` blocks**: `test "name" (w : World) { ... }` and `bench "name" (w : World) { ... }` take the test binary's own `World` (the one `main` receives), so a test can do IO directly (files, processes, environment, clock, `io_println`), like a Go test.
  The parameter list is optional;
  when written it must be exactly one parameter of type `World` with any name (`_w` for an unused one), without `mut` / `into` / a label / a default.
  Any other list — empty `()`, two parameters, another type — is `E_TEST_PARAMS` at the offending parameter, with a `"maybe"` edit rewriting the list to `(<name> : World) `. A `test` / `bench` block under `#![no_io]` / `#![render_thread]` (its file), `[no_io] enabled = true` (a production source of its package;
  `*_test.pion` files are not covered, §6, so they may take `World`) or a `#no_io` attribute written right above it is checked like a `#no_io` function: a `World` parameter, a World IO builtin (`fs_mmap_ro`, `fs_write_atomic_bytes`, ...) or a closure taking or capturing `World` inside it is `E_NO_IO_VIOLATION` (a rejected parameter is then typed as an error so its uses report nothing further). After `E_TEST_PARAMS`, a named parameter is bound (as `World` when written as `World`, an error type otherwise) so the body reports nothing further about it.
  `pionc query defs --json` writes the parameter into a bench's `"sig"` (`bench "name" (w : World)`) and adds `"world":true`.
  - Codegen: a package whose tests take no `World` emits exactly the SSA it emitted before (`$pion_test_fn_<i>()` in the `$__pion_test_fns` table, called as `call %fn()`), so its test binaries are byte-identical.
    As soon as one test of the package takes `World`, every `$pion_test_fn_<i>` of that package is emitted as `(l %p0)` and the dispatcher passes `main`'s `%w` (a World-free test ignores it): the table keeps one signature, which Wasm32's typed `call_indirect` requires.
    A `World` bench's runner gains a trailing `l` parameter (called directly, no table). Both run under the native batched runner, `--isolate`, `--no-run` and the Wasm32 batch runner unchanged;
    a test that changes the process state (cwd, environment variables, signal dispositions) must restore it itself or be run with `--isolate`, because batched tests share one process.
- **`bench "name" { ... }` blocks** (AST: `TestDecl` with `is_bench : true`;
  `bench_loop` is `Stmt::SBenchLoop(Array[Stmt], Span)`) are type-checked by `pionc check`, formatted by `pionc fmt`, stripped to **0 bytes** by `pionc build`, `pionc run` and `pionc test`, and compiled only by `pionc bench` (§5.8, `--release` by default).
  - **Simple form** `bench "name" { <body> }`: the whole body is the timed iteration.
  - **Fixture form** `bench "name" { <setup>; bench_loop { <body> }; <teardown> }`: statements before `bench_loop` run once before timing, statements after it run once after timing;
    only the `bench_loop` body is repeated and timed (and is the only window sampled under `pionc bench --profile`). Setup bindings are visible inside `bench_loop` and in the teardown.
  - The last non-`Unit` expression of the timed body is automatically passed through `black_box(...)` (§3.3) and then released, so its computation cannot be removed as dead code.
  - Rules (all reported by `pionc check`): `bench_loop` anywhere other than as a direct top-level statement of a `bench` block — including inside nested blocks, loops, `if`/`match` arms and closures, or inside `test`/`fn` bodies — is `E_BENCH_LOOP_CONTEXT`;
    a second `bench_loop` in the same `bench` is `E_BENCH_LOOP_DUPLICATE`;
    `return` inside `bench_loop` (outside a nested closure), and `break`/`continue` that would leave `bench_loop` itself (i.e. not inside an inner `while`/`for` loop), are `E_BENCH_LOOP_CONTROL_FLOW`. `bench_loop` is rejected in `#verify` / Lean extraction.
  - Top-level `let` constants used by a bench are initialized once and (except mutable `!Send` globals, §1) immortalized (`pion_rc_immortalize`), so RC operations on them are not real RC traffic;
    build per-iteration fixtures in setup instead (see `BEST_PRACTICES.md` §6).
- Files named `*_test.pion` (in the package root, `src/`, or `tests/` when `tests/` does not contain its own `pion.toml`) belong to their package only under `pionc test` (the root package of a workspace, or a directory target);
  `check`, `build`, `run` and `bench` skip them, so `bench` blocks belong in non-`*_test.pion` package files (e.g. `*_bench.pion`).
  Only these files may `import` the package's `[dev-dependencies]` (§6).
- A struct field may be written `pub name : Type` (MoonBit compatibility); the fields of a `pub struct` are always visible to importers.
- **Built-in method parameters**. A direct call to a built-in method must supply exactly the declared number of arguments, excluding the receiver.
  A missing or extra argument reports `E_ARITY_MISMATCH` at the call, and the checker still visits the argument expressions.
  For example, `xs.length()`, `xs.push(value)` and `m.set(key, value)` take zero, one and two arguments respectively.
  The selected signature also supplies `param_tys` to `query types`, even if an argument is missing.
  `String` and `StrView` accept `trim()` or `trim(chars)` (also `chars=`), the integer formatting methods accept `to_string()` or `to_string(radix=base)`, and a mutex accepts `unlock()` or `unlock(value)`.
  `FixedArray.blit_to` requires `dst` and `len` and accepts optional `src_offset` and `dst_offset`, with all four slots in the declared signature.
  A method resolved through a trait or user declaration follows that declaration's parameter rules.
- **Trait method parameters**: labeled (`w~`) and optional (`opt?`, an `Option[T]` inside the impl) parameters of a trait method are declared once, in the `trait`, the single source of truth for every call.
  Every call path (`x.m(...)` on a concrete or built-in type, on `T : Trait` and on `dyn Trait`, and the static `T::m(...)` / `Type::m(...)`) resolves its arguments against the trait's declaration as a function call does: named and punned arguments, `opt=v` / `opt?=o`, an omitted `opt?` passed as `None` of its type, and `E_TYPE_MISMATCH` for unknown, duplicate, missing or extra arguments.
  A call that writes every parameter positionally still passes them in declaration order, labels included.
  A trait method with only plain parameters called with another number of arguments is `E_ARITY_MISMATCH` on every path.
  No trait method parameter takes a default, not even a literal (`E_TRAIT_METHOD_SIGNATURE` at the trait declaration):
  an omitted default would be an expression re-evaluated at each call site, through every impl, bound and `dyn`, in another package's context, so every analysis of a caller's body would have to see through it.
  A fallback is an `opt? : T` the impl resolves (`opt.unwrap_or(d)`), or the caller's argument.
  An `impl` method must declare each parameter with the trait's label or `?`, and a labeled or optional one with the trait's name, since named arguments bind by the trait's names (`E_TRAIT_METHOD_SIGNATURE`).
  A positional parameter may be renamed.
  No method of an `impl Trait for T` block takes a default, a method the trait does not declare included (`E_TRAIT_METHOD_SIGNATURE`).
  The receiver `self` of a trait method and of its impl is a plain parameter: `self~` / `self?`, typed or not, is `E_TRAIT_METHOD_SIGNATURE`.
  A user `struct` or `enum` cannot be named after a built-in type (`E_DUP_DEF` where it is declared): neither a scalar (`Int`, `Int64`, `Int8`, `UInt`, `UInt64`, `Byte`, `Char`, `Bool`, `Double`, `Float` / `Float32`, `Unit`, `Never`, `Ptr`, `String`, `StringBuilder`, `Bytes`, `ImmBytes`, `StrView`, `BytesView`, `ImmBytesView`, `World`, `Scope`, `AtomicInt`) nor a generic container (`Array`, `FixedArray`, `ImmArray`, `Option`, `Result`, `Map`, `Channel`, `Mutex`).
  In a type position these names always mean the built-in type, so such a type was reachable only through a literal or a qualified path, and an impl for it attached to the built-in;
  `Strong` and `Weak` stay shadowable (a package's own declaration of that name wins).
  `struct`, `enum` and `trait` names share one name space per package, across its files: the first declaration of a name in file order owns it, and every later `struct`, `enum` or `trait` of that name is `E_DUP_DEF` where it is declared and is otherwise ignored (it registers no fields, variants, methods or `#derive` output).
  A static trait method named like a variant of its enum target is `E_DUP_DEF` at the impl: `Type::m(...)`, and a bound's `T::m(...)` once monomorphized, always build the variant.
  (One named like an inherent method is reached through a bound, while `Type::m(...)` picks the inherent method.)
  A built-in generic container in a type position takes its type arguments (`Array[T]`, `FixedArray[T]`, `ImmArray[T]`, `Option[T]`, `Channel[T]`, `Mutex[T]`, `Map[K, V]`, `Result[T, E]`): a bare `Array` or a short `Map[K]` is `E_ARITY_MISMATCH` (it used to stand for `Array[<error>]` with no diagnostic).
  The target of an `impl Trait for T` of a user trait is a type without type parameters (a struct, an enum, `Int`, `String`, `Bytes`, ...): user traits have no generic impls yet, so a generic struct or enum or a built-in container (`Array`, `FixedArray`, `Map`, `Option`, `Result`, ...) is `E_TYPE_MISMATCH` as a target, bare (`impl Tr for Box`) or instantiated (`impl Tr for Box[Int]`).
  Its type is `Self` (in an impl `self`, `self : Self` or the impl's target type itself, in every method of the block): any other type (`self : Option[Self]`) is `E_TRAIT_METHOD_SIGNATURE`, and an optional value is a later parameter `p? : T`.
  The trait decides which methods have a receiver: an impl method names its first parameter `self` exactly when the trait method does (`E_TRAIT_METHOD_SIGNATURE`;
  no edit, since renaming the parameter alone could leave or rebind the body's uses of the old name), so `Type::m(...)`, `T::m(...)` and `x.m(...)` classify every impl's method alike.
  `into` is not allowed on trait method parameters (`E_TRAIT_METHOD_SIGNATURE`).
  As for functions this costs nothing at run time: every call site passes every argument (Native, Wasm32 and `pionc extract-lean` alike).
- **Static trait methods**: a trait method whose first parameter is not `self` (`fn parse_arg(s : String) -> Option[Self]`, `fn zero() -> Self`, `fn add(a : Self, b : Self) -> Self`) is called by path (`T::m(...)` / `Type::m(...)`);
  one whose first parameter is of type `Self` (`add`) can also still be called on a value (`x.add(y)`), the others (`parse_arg`, `zero`) cannot.
  This is decided by the trait's declaration alone, for a concrete receiver (`5.m()`) and a type parameter's bound alike, whatever the impl's parameter types:
  a static method of `trait G { fn mk(n : Int) -> Self }` is called by path even on an `Int`, by `impl G for Int`.
  The first parameter has exactly the type `Self`: a labeled one (`fn lab(a~ : Self, b : Int)`) takes the receiver as `a` (`x.lab(1)`, by path `T::lab(a=x, 1)`), while `a? : Self`, `Array[Self]` and `Option[Self]` are called by path only.
  Calling a static method on a value is `E_TYPE_MISMATCH` ("unknown method `mk` on type `Int`: `G::mk` is a static method"), whose fix-it names the path call (`Int::mk(5)`, `Int::mk(<value>)` for a receiver it cannot quote).
  It carries no edit: whether `Int::mk` resolves back to this method is not checked (an enum variant of that name wins).
  An inherent method (`fn Type::m`, no trait) keeps its own rule: it can be called on a value when its first parameter is `self` or of type `Type`.
  - `T::m(args)` where `T` is a type parameter in scope resolves `m` among the trait bounds of `T` (`T : A + B`, local, imported `pkg::Trait` or a `pub use` re-export), with `Self` replaced by `T` in the parameter and return types;
    the arguments resolve against the trait's declaration (trait method parameters above), and the return type participates in inference like any call (`let v : Option[Int] = parse_as("42")` instantiates `parse_as[T : FromArg]` with `T = Int`). Two bounds declaring `m` is `E_AMBIGUOUS_TRAIT_METHOD`;
    no bound declaring it is `E_TYPE_MISMATCH`;
    a method whose first parameter is `self` is `E_TYPE_MISMATCH` ("takes `self` and is not a static method": call it on a value).
  - `Type::m(args)` on a built-in (`Int::parse_arg`), local or imported (`pkg::Type::m`, also through a `pub use` alias) struct or enum calls the `m` of its `impl Trait for Type` (local or from any imported package) when the type has no inherent `Type::m` (inherent methods and enum variants win);
    two impls of the type declaring `m` is `E_AMBIGUOUS_TRAIT_METHOD`, a `self` method is `E_TYPE_MISMATCH` as above.
  - Code generation is monomorphized: Native and Wasm32 (dev / `--release`, per-package units and `.pionstub` generic bodies) call the concrete impl method directly.
    `#verify` / `pionc extract-lean` passes the trait dictionary;
    a static method is a dictionary field without a receiver (`seed : Result Self`, `weight : I64 → Result I64`) and an impl whose methods are all static still gets its target as `Self`.
  - Only static methods are path-call candidates and only methods whose first parameter is `self` or of type `Self` are method-call (`t.m(...)`) candidates, so a static `A::foo()` and a `B::foo(self : Self)` of two bounds (or two impls of a type) coexist: `T::foo()` / `Int::foo()` calls `A`'s, `v.foo()` calls `B`'s, and `E_AMBIGUOUS_TRAIT_METHOD` needs two static candidates.
  - `mut_global`: a mutable top-level `let` reached through `T::m` (per instantiation) or `Type::m` (including an impl declared by an imported package for a built-in or foreign type) is `E_NOT_SEND` across `spawn`, like a method call.
    When the `spawn` is inside the generic fn itself (`fn f[T : Mk](...) { ... spawn(s, fn() { T::mk() }) }`, also through generic helpers and generic forwarding, across packages via `.pionstub` `sp_dep:` marks), the obligation is checked at every concrete instantiation: `f(w, 1)` is `E_NOT_SEND` ("across a thread boundary in `f` ..., instantiated here") when `impl Mk for Int` reaches a mutable global.
    The same holds for every thread-crossing boundary inside the generic fn (`spawn`, `Channel::send`, `Mutex::new` / `set` / `unlock`) and for values reaching it through locals: a closure calling `T::m` bound to a local (`let f = fn() { T::mk() }; spawn(s, f)`), reassigned to one, pushed into a local container, moved (`(move f)()`) or called from another local closure (`let g = fn() { f() }`).
  - A trait method is never a first-class function value by path: a static `T::m` / `Type::m` without a call is `E_TYPE_MISMATCH` (wrap it in a closure `fn(x) { T::m(x) }`), one taking `self` is `E_TYPE_MISMATCH` (call it on a value: `value.m(...)`). Because `dyn Trait` requires `self : Self` first in every method, a trait with a static method (one whose first parameter is of type `Self` included) is not object-safe (`E_TYPE_MISMATCH`).
- **Derives (`#derive(Json)`, `#derive(Show)`)**: a `struct` or `enum` (generic or not) marked `#derive(Json)` gets an encoder and a decoder, `#derive(Show)` a debug renderer.
  They are ordinary declarations synthesized in front of type checking (after import aliases and `pub use` references are resolved, before any declaration is registered), then checked, monomorphized and compiled — native and Wasm32 — exactly like hand-written ones;
  nothing in PIR, QBE, LLBC or the runtime knows about them, and a package with no `#derive(Json|Show)` is compiled exactly as before.
  - **Provider contract**: the compiler knows only trait names.
    `#derive(Json)` uses the one import of the same file whose package exports `pub trait WriteJson { write_json(self : Self, sb : StringBuilder) -> Unit }` and `pub trait FromJson { fn read_json(r : Reader) -> Result[Self, DecodeError] }` (std/json, `json = { std = true }`), `#derive(Show)` the one exporting `pub trait Show { show(self : Self, sb : StringBuilder) -> Unit }` (std/fmt);
    the generated code reaches them through that import's alias (`import "json" as j` gives `j::WriteJson`) and also calls the provider functions listed in §7 (`write_array`, `write_option`, `write_map`, `sorted_keys`, `write_json_string`, `read_array`, `read_option`, `read_map`, `key_error`, `index_error`, `reader`, `finish`, the `Reader` methods;
    `fmt::write_array` / `write_option` / `write_map` / `sorted_keys` / `write_string_lit`). No such import is `E_DERIVE_NO_PROVIDER` (its edit inserts the `import` once per file, on a line of its own after the last token of the file's last `import`, or with none of a line-1 shebang and the file-level `#![...]` attributes before the first declaration, and only when no other token follows that token on its line: `"machine"` when exactly one dependency in `pion.toml` provides the traits, `"maybe"` for the standard library's package when none does, whose `pion.toml` line the fix-it names since an edit cannot write it;
    no edit when several dependencies provide them or an import of that name is already there), imports of two different providing packages are `E_DERIVE_AMBIGUOUS_PROVIDER`, and two aliases of one package are one provider (the first is used: the single-file `.pionstub` of a multi-file package keeps every file's import). Such an import counts as used for `L_UNUSED_IMPORT` even without an `alias::` reference.
  - **What is generated**: for a non-generic type, `impl <alias>::WriteJson for T`, `impl <alias>::FromJson for T` and `impl <alias>::Show for T` (so `json::to_string(v)`, `json::from_str(text)`,
    `fmt::show(v)` and any function bounded by these traits accept it). User traits have no generic impls yet,
    so a generic type `T[A, ...]` gets bounded generic inherent methods with the same names instead — `fn T::write_json[A : WriteJson, ...](self, sb)`, `fn T::read_json[A : FromJson, ...](r)`,
    `fn T::show[A : Show, ...](self, sb)` — plus `fn T::to_json_string(self) -> String`, `fn T::from_json_str(text) -> Result[T[...], DecodeError]` and `fn T::show_string(self) -> String`: such a type,
    and a top-level `Array[T]`, cannot be passed where a `WriteJson` / `FromJson` / `Show` bound is required (`E_TRAIT_NOT_IMPLEMENTED`, whose fix-it then names these methods;
    for arrays use `json::array_to_string` / `json::array_from_str` / `fmt::show_array`, for maps `json::map_to_string` / `json::map_from_str`). Calls written as `v.write_json(sb)`, `T::read_json(r)`, `v.show(sb)` work for both kinds and stay valid when generic impls arrive and the methods become trait impls.
    Field types: primitives and other types with the impls call them;
    `Option[E]`, `Array[E]` and `Map[String, E]` with an argument-free `E` call the provider's generic functions;
    nested containers (`Array[Option[T]]`, `Map[String, Array[Int]]`), tuples (JSON arrays) and generic types are expanded in place, decoders through private helpers `T::d__read_<n>` so error paths stay complete.
    `Float`, `Bytes` / `ImmBytes` / `BytesView` / `ImmBytesView`, `FixedArray` / `ImmArray`, `Map` with non-`String` keys, functions and `dyn` values are `E_DERIVE_UNSUPPORTED` under `#derive(Json)` (fix-it: the representable alternative);
    `#derive(Show)` takes every type that has `Show`.
  - **JSON shape**: an object with the fields in declaration order;
    an enum is externally tagged — a payload-less variant is the string `"Name"`, one payload `{"Name": v}`, several `{"Name": [a, b]}` (the decoder also takes `{"Name": null}` for a payload-less one);
    recursion works through `Array` / `Option` / `Map`. Field and variant attribute (one per member, written on the line before it, fail closed): `#json(rename = "key", default = <expr>, skip)` — `rename` (non-empty plain UTF-8 string literal, fields and variants) sets the JSON key;
    `default` (fields) is a Pion expression of the field's type evaluated only when the key is missing, in a function of its own that sees top-level names only (a mismatch is reported on the expression);
    it is code of its file like any other (that file's import aliases, private functions, constants and types), so `.pionstub` keeps what it reaches with real signatures and bodies, the way it does for a `pub` default argument, and a package with a `pub` generic `#derive(Json)` / `#derive(Show)` type exports its internals like one with `pub` generic fns (the expansion has them), so dependents link the type's private `d__default_<field>` helpers instead of re-monomorphizing them;
    `skip` (fields) leaves the field out of the output and ignores its key on input, taking `default`, which may be left out only for `Option[_]` fields.
    Unknown keys (with a did-you-mean hint), repeated keys, a missing `=` or value, `default` / `skip` on a variant, `skip` without a value, two members under one JSON key, any other attribute on a member and `#json` on a type without `#derive(Json)` are `E_DERIVE_ATTR`. Decoding rules are in §7.
  - **Container attribute**: `#json(rename_all = "<case>", tag = "<key>", content = "<key>")`, written above a `#derive(Json)` `struct` (`rename_all` only) or `enum`, before or after its `#derive(...)`, at most once;
    each value is a non-empty plain UTF-8 string literal.
    `rename_all` is one of serde's eight cases, spelled exactly: `"lowercase"`, `"UPPERCASE"`, `"PascalCase"`, `"camelCase"`, `"snake_case"`, `"SCREAMING_SNAKE_CASE"`, `"kebab-case"`, `"SCREAMING-KEBAB-CASE"`.
    It applies to every field (struct) or variant (enum) without a `#json(rename = ...)`, which wins.
    `lowercase` / `UPPERCASE` change only the case of ASCII letters (`user_id` → `user_id` / `USER_ID`, `MessageCreated` → `messagecreated`);
    the other six split the name into words at `_` (runs of it count once) and at ASCII case changes — before a capital that follows a lowercase letter or digit (`fooBar`, `v2Api`) and before the last capital of a run followed by a lowercase letter (`HTTPRequest` = `HTTP` + `Request`, `GetURL` = `Get` + `URL`) — and join them again (`HTTPRequest` → `http_request`, `httpRequest`, `HttpRequest`, `http-request`;
    `Http2Url` → `http2_url`);
    leading and trailing `_` are kept as written, and bytes outside ASCII stay unchanged inside their word.
    Two members whose final keys are equal are `E_DERIVE_ATTR` (`foo_bar` and `fooBar` under `camelCase`).
    On an enum, `tag` alone makes it internally tagged: a variant is an object holding `"<tag>": "<variant key>"` next to its payload's own keys (`{"type":"ping"}`, `{"type":"message_created","id":1,"text":"hi"}`);
    a payload must encode as an object — a variant with two or more payloads is `E_DERIVE_ATTR`, and one whose payload is a primitive, `String`, `Option[_]`, an array or a tuple is `E_DERIVE_UNSUPPORTED` (fix-it: a struct or `Map[String, V]` payload, or `content`);
    a payload of another type that writes something other than an object panics when encoded (`json::write_tagged_object`).
    The payload object's own keys must not include the `tag` key: as in serde, this is not checked, and encoding writes the key twice (decoding then reports `Duplicate`).
    `tag` with `content` makes it adjacently tagged: `{"<tag>": "<variant key>", "<content>": <payload>}`, the payload of several being an array (`{"t":"PAIR","c":["s",true]}`), a payload-less variant having no `content` key.
    `content` without `tag`, `tag` equal to `content`, and `tag` / `content` on a struct are `E_DERIVE_ATTR`, and so is `#json(...)` above anything else (a function, `let`, `trait`, `impl` or method) or on a type without `#derive(Json)`.
    Output matches serde_json's for the same attributes (`std/json/e2e`), except that serde does not split acronyms or digits in `rename_all` the way this does.
  - **Show shape**: one line, `Name { f: v, ... }` (`Name {}`), `Variant(a, b)` / `Variant`, `[a, b]`, `Some(v)` / `None`, `{"k": v}` (keys in byte order), `(a, b)`;
    strings and characters as Pion literals (`"a\n\""`, `'c'`, malformed UTF-8 bytes as `\xHH`), `Double` with a `.0` when integral.
  - **Positions and tooling**: synthesized nodes carry spans on the line of the field / variant / attribute they come from, with column `1073741824 + (origin column << 12) + n`, so every checker table keyed by span stays unique;
    diagnostics map such a span back to the origin column and prefix the message with `in code generated by `#derive`: `, a repeat of an error already reported on that line is dropped, and no `edits` target generated code.
    Profiles and panics name the real file and line.
    `.pionstub` and `.pionsig` carry `#derive(...)` and `#json(...)` (a container `#json(...)` on the line after `#derive(...)` in the stub, keys in the order `rename_all`, `tag`, `content`;
    the `.pionsig` type line gets a ` #derive(Json, Show) #json(rename_all = ...) field=#json(...)` suffix), dependents re-expand them;
    which package provides the traits is part of a `pub` derived type's API but of no signature, so `.pionsig` ends with sorted `// @pion-derive-provider <Type>|<Json|Show>=<package id>` lines (canonical package ids: an alias rename or an unrelated import leaves the `.pionsig` byte-identical, swapping the provider changes it and so invalidates dependents' `pionc check`;
    `parse_pionsig` skips them, and a package without `pub` `#derive(Json|Show)` types has none);
    `pionc fmt`, `lint`, `query defs` / `analyze`, `doc` and stubs see the declarations as written (`SourceFile.user_decls` hides the expansion, which is idempotent when `check --server` re-checks a file). Generated functions are never `#verify` (calling one from `#verify` code is `E_VERIFY_UNVERIFIED_CALLEE`) and `extract-lean` does not emit them.
- **Trait objects (`dyn Trait`)**: `dyn Trait` / `dyn pkg::Trait` is a type usable anywhere a type is (parameters, returns, locals, struct fields, `Array[dyn T]`, `Option[dyn T]`). A value of any type with an `impl Trait for Type` (structs, enums, `Int`, `String`, ...) converts to `dyn Trait` implicitly where that type is expected (`let d : dyn Describe = Dog::{ ... }`, arguments, returns, array literal elements, `push`, `Some(...)`) or explicitly with `expr as dyn Trait`;
  a type without the impl is `E_TRAIT_NOT_IMPLEMENTED` (with an `impl` skeleton edit). Method calls on a `dyn Trait` value dispatch dynamically and are type-checked against the trait's signatures.
  - **Object safety**: every method of the trait must take the receiver `self : Self` as its first parameter (a static `fn take(v : Self)` has none), must not mention `Self` in any other parameter and must not return `Self`;
    otherwise `dyn Trait` is `E_TYPE_MISMATCH` ("trait `T` is not object-safe ..."). An unknown trait name is `E_UNKNOWN_TRAIT`;
    a private trait of an imported package is `E_PRIVATE_SYMBOL`.
  - `dyn Trait` is `!Send` (it may hide a non-`Send` value): capturing one in `spawn` or sending it over a `Channel` is `E_NOT_SEND`. `==`/`!=` are not defined on it.

### 3.3 Statements & Expressions
- `let x = expr` / `let x : Type = expr` / `let mut x = expr`
  - `Map([(k1, v1), ...])` evaluates and inserts its pairs left to right (a later duplicate key replaces the earlier value);
    `Map(pairs)` takes an `Array[(K, V)]`. `K` / `V` come from the expected `Map[K, V]`, else from the pairs;
    a pair of another type is `E_TYPE_MISMATCH`.
  - When the payload type of an `Option` or the success type of a `Result` is unresolved, `unwrap_or` can infer it from the default value or the expected result type.
    A diverging default such as `panic("boom")` reports `E_MISSING_TYPE` if neither the receiver nor the context determines the payload type.
  - An unannotated empty collection (`let xs = []`, `Array::new()`, `Array::with_capacity(cap)`, `ImmArray::new()`, `let m = Map([])`, `Map()`, `Map::new()`, `Map::with_capacity(cap)`,
    including when placed as the tail expression of a block `{ ...; [] }`) or an unannotated binding initialized by an under-constrained generic call or generic struct/container/tuple initializer returning a generic `struct`,
    `enum`, `Option`, `Array`, `FixedArray`, `ImmArray`, `Map`, tuple containing materialized unresolved polymorphic elements (`let b = (0, [1, 2, 3], Option::None)` — excluding the unconstructed arm of a `Result` or unannotated `Channel`/`Mutex` such as `(1, Ok(2))` or `(1, Channel::new(1))`),
    or `Result` whose constructed payload itself contains a materialized unresolved nested type (`let r = Ok(Option::None)`;
    a plain `let r = Ok(1)` whose only unresolved side is the unconstructed arm is not pending) (`let m = make_box()`, `let c = Cell::{ item: None }`) takes its concrete type, within its own block,
    from (1) a concrete expected-type use — including directly or nested inside a struct literal, tuple, `Some`/`Ok`/`Err` constructor, block, `if`,
    or `match` in the block's tail expression or a later `return` (forward hint applies only to empty collections, generic/container initializers, and tuples containing polymorphic elements,
    never to scalar `let` bindings), a typed parameter/field/annotation/assignment (including generic function/method arguments where a pending identifier is deferred to pass 1 so sibling arguments can bind the shared type parameter first),
    or either side of `==`, `!=`, or `physical_equal` against a concrete operand, else (2) a method call (`xs.push(v)`, `xs.contains(v)`, `m.set(k, v)`, `m[k] = v`,
    or a generic method whose arguments and expected return type determine all remaining type parameters at once),
    a mutable field assignment on a pending generic struct (`r.val = Some(v)`) that determines all remaining type parameters at once,
    or an indexed element assignment/binary operation with a concrete operand (`arr[i] = arr[i] + x`;
    `if`/`match` branches propagate a concrete non-`Never` branch type to subsequent branches when the expected type is absent or unresolved). Full refinement replays trait-bound and `Eq` checks at the original generic call site (`E_TRAIT_NOT_IMPLEMENTED`). Before its type is fully refined,
    any use of a pending binding that does not fully determine its type—except zero-argument built-in queries (`length`, `is_empty`, `clear` on `Array`, `FixedArray`, `ImmArray`, or `Map`, and `is_none`,
    `is_some` on `Option`) and pure tag-only `Option` checks (`is None` / `is Some(_)` or `match` arms using only `_`, `None`,
    `Some(_)` without binding any payload or whole value)—fails closed immediately with `E_MISSING_TYPE` (including plain value reads/aliases `let m2 = m`, field/tuple-index access `m.keys` / `t.0`,
    passing to unconstrained parameters, array/tuple elements, untyped indexing `let x = xs[0]`, assignments/indexed assignments with unresolved operands,
    and any user-defined method call that leaves receiver type parameters unresolved;
    indexing or index-assigning a non-indexable pending generic struct reports `E_TYPE_MISMATCH` directly). Unannotated tuple destructuring (`let (x, y) = ...`) whose inferred tuple contains materialized unresolved element types (excluding the unconstructed arm of a `Result` or unannotated `Channel`/`Mutex`) likewise fails closed with `E_MISSING_TYPE`. A rebinding of the same name ends the search;
    any binding still pending at block end is `E_MISSING_TYPE`. Likewise, an unannotated closure whose inferred return type still contains an unresolved type inside a container, generic `struct`/`enum`, or function type after contextual/branch refinement fails closed with `E_MISSING_TYPE` (see Closures below). Likewise, any non-diverging generic call whose unbound type parameter carries a trait bound, appears in the return type or a non-`self` parameter type, or participates in body `Eq`/`Map`-key/operator obligations fails closed with `E_MISSING_TYPE` unless resolved by context or deferred binding refinement (e.g. `ignore(None)` requires a type annotation, whereas unconstrained phantom type parameters with no bounds or body obligations are permitted;
    an unannotated closure parameter whose inferred type contains unresolved type-parameter holes may be refined from typed usages inside the closure body to bind the enclosing generic call's type parameter, including a direct call of an unannotated function-typed parameter — in the closure body or in a nested closure — whose non-`Never` argument types and expected result type fill the holes in place (`rt.fork(fn(k) { k(Exit::Succeeded(())) })` refines `k : (Exit[Unit]) -> Unit`;
    a later conflicting call is `E_TYPE_MISMATCH`, and calls that leave a hole unconstrained stay `E_MISSING_TYPE`);
    and `?` in statement position—`if cond { fail()? }`, non-tail `fail()?; next()`, or loop bodies—refines an unresolved `Ok`/`Some` type parameter to `Unit` while checking trait bounds, whereas value-position `let x = fail()?` remains fail-closed `E_MISSING_TYPE` and typed `let x : T = fail()?` propagates `Result[T, _]` / `Option[T]`). In array literals whose leading element is under-specified (such as `[None, Some(x)]`), the first concrete element refines the array's element type and rechecks subsequent elements against it.
    Codegen reuses the checker's inferred type, so heap elements are always owned (`pion_arr_new(n, 1)`). `Array::with_capacity(cap)` clamps negative `cap` to `0` and preallocates backing storage (`pion_arr_new`);
    `Map::with_capacity(cap)` validates `cap : Int` and preallocates backing storage for monomorphized value-key maps (`next_pow2(max(16, cap * 4 / 3 + 1))`) or constructs an empty map.
 - **Map Key Types & Monomorphized Value-Key Storage (P76 / Wave L0)**: `Map[K, V]` supports `String`, all 10 scalar types (`Int`, `Int64`, `UInt`, `UInt64`, `Double`, `Float`, `Bool`, `Byte`, `Int8`,
   `Char`) and unit enums without custom `impl Eq`, plus compile-time monomorphized composite value keys: tuples `(T0, ..., Tk)` (`2..6` fields) and immutable pure-scalar POD structs (`1..6` non-`mut` fields) without custom `impl Eq` whose fields are all from those hashable scalar types (mutable/heap-field keys and any type transitively carrying a custom built-in `impl Eq` are rejected with `E_MAP_KEY_TYPE`). Floating-point keys (`Double` and `Float`,
   both standalone and inside composite tuple/struct keys) normalize `-0.0` to `+0.0` (`0`) before hashing and compare with IEEE-754 equality (`ceqd`/`ceqs`),
   so `-0.0` and `+0.0` always hash to and hit the same slot identically on Native and Wasm32;
   `NaN` keys never match, so each `set` inserts a new entry (`#verify` rejects `Map` keys containing `Double`/`Float`). Each concrete value-key `Map[K, V]` monomorphizes to a compact single-buffer SwissTable layout (`1 B` control fingerprint + naturally-packed key/value slots, e.g. `17 B/slot` for `Map[(Int, Int, Int), Int]`) with backward-shift deletion, zero key heap allocation when destructuring tuple/struct literals at call sites, zero-alloc `m.get(k).unwrap_or(d)` scalarization, and recursive `Mutex` freeze support.
- Tuple destructuring & element indexing: `let (a, b) = expr` / `let (a, _, c) : (T1, T2, T3) = expr` (`_` ignores an element), and `t.0` / `t.1` tuple element access;
  tuple literals propagate element expected types (`(n, None)` as `(Node, Option[Node])` uses null-niche `0`).
  Tuple indices chain from left to right, so `t.0.1` means `(t.0).1`.
  Only a single `.` token prevents the following digits from absorbing a fractional part, so `0.1` remains a floating-point literal after `..`, `..<` or `..=`.
- Assignment & compound assignment: `x = expr`, `obj.field = expr`, `arr[i] = expr`, and `+=`, `-=`, `*=`, `/=`, `%=`, `&=`, `|=`, `^=`, `<<=`, `>>=` (receiver/index evaluated once;
  `+=` also supports `String` concatenation). The target must be a place — a variable `x`, a field `obj.field` (the receiver may be any expression, e.g. `make_box().field = v`) or an element `arr[i]`;
  outside a C-style `for` initializer's `x = init` shorthand, assigning to a bare identifier `x` requires an already-declared `let mut` local binding (assigning to an undefined variable, a constant, or a top-level function/constructor is `E_TYPE_MISMATCH`). Assigning or compound-assigning to any non-place expression (a function or method call `t.time() = v` / `t.time() += v`, a literal, an operator expression `(a + b) = v`, a struct literal, tuple, `if` / `match` / block expression, …) is `E_TYPE_MISMATCH` ("cannot assign to non-place expression"), reported once at the target with both sides still checked
- Struct literals: field shorthand `Foo::{ x, y }` and functional update `Foo::{ ..base, x: 1 }` (copies non-overridden fields with RC retention)
  - `S::{ ..base, f: e }` evaluates `base` and reads the fields it supplies before evaluating any override `e`;
    a mutation of `base` made by `e` does not affect the new value.
    Struct literals reject duplicate field initializers (with or without `..base`) and, without `..base`, reject any missing field in declaration order (`E_TYPE_MISMATCH`).
  - Anonymous struct literals `{ x: 1, y: 2 }` / `{ ..base, x: 1 }` take their struct from the expected type (annotations, typed container elements and `push`/`set` values, `Option`/`Result` payloads, parameters including default and labeled ones, return values, `if`/`match` branches, tuple elements, struct fields, top-level constants) or from a struct-typed `..base`. Without such a context `pionc check` reports `E_TYPE_MISMATCH` "cannot infer struct type for anonymous struct literal `{ ... }`" (`expected` is the non-struct expected type, else `explicit struct type`);
    a non-struct `..base` reports "struct update base must be a struct type, found `<Ty>`" (not repeated when the base already reported an error). Fix-it: write `StructName::{ ... }` or add a struct type annotation.
- Control flow:
  - `if cond { ... } else if cond2 { ... } else { ... }` (expression when all branches yield same type;
    when the expected type is absent or unresolved, a concrete non-`Never` `then` branch type is propagated as the expected type of the `else` branch, symmetric with `match`;
    `expr is Pattern` and `if let Pattern = expr` bind pattern variables — including nested tuple/variant patterns such as `Some((a, b))` and `Ok((a, (b, c)))` — into the matching branch, `&&` right-hand side, or enclosing block). In any `&&` expression (including inside `!`, `||`, value positions such as `let b = (p is Some(x) && use(x))`, and `match` guards), `is` bindings on the left-hand side are in scope on the right-hand side;
    inside non-escaping contexts (`!(...)`, `||`, value-position `&&`), those bindings are strictly local to the `&&` and do not escape into surrounding branches or shadow outer bindings after the `&&`, whereas `p is Some(x) || use(x)` never exposes `x` to the right-hand side.
  - `guard cond else { diverge_block }` and `guard expr is Pattern else { diverge_block }` (early exit on mismatch;
    binds pattern variables into the enclosing block for subsequent statements;
    the `else` block is statically verified to diverge on every reachable path via `return`, enclosing-loop `break`/`continue`, `panic`/`abort`, a `-> Never` function/method/closure call, a pure-Pion generic call whose return type is an unconstrained type parameter `T` not appearing in any parameter type (recommended to migrate to `-> Never`), all-branch-diverging `if`/`else` or exhaustive `match`, or `while true` with no reachable outer `break` — otherwise `E_GUARD_ELSE_NOT_DIVERGE`;
    `return` inside a nested closure, `break`/`continue` outside a loop or inside a nested loop/closure, and `debug_assert(...)` (erased in release builds) do not diverge the `guard`). `Never` is a first-class bottom type (`ty_compat(T, Never)` holds for any `T`, while `ty_compat(Never, T)` holds only for `Never`;
    `Option`/`Result`/tuple, mutable containers `Array`/`FixedArray`/`Map`/`Channel`/`Mutex`, and nominal generic `struct`/`enum` types are all invariant in their type arguments, and function types are contravariant in parameter types and covariant in return type;
    a `-> Never` function, method, or closure body must statically diverge).
  - `while cond { ... }` (including `while expr is Pattern { ... }` and `while let Pattern = expr { ... }`)
  - `for i = 0; i < n; i = i + 1 { ... }`, `for i in start..end { ... }` / `for i in start..<end { ... }` (half-open `[start, end)`), `for i in start..=end { ... }` (closed `[start, end]`, overflow-safe), `for x in arr { ... }` and `for i, x in arr { ... }` (`Array[T]`, `FixedArray[T]`, and `ImmArray[T]`). In a C-style `for x = init; cond; step { ... }` whose initializer is a bare identifier assignment, the initializer desugars to a fresh loop-scoped mutable binding `for let mut x = init; cond; step { ... }`: `init` is evaluated in the enclosing scope (so `for x = x + 1; ...` reads the outer `x`), the binding shadows any outer `x` without modifying it, and it goes out of scope when the loop ends.
    Non-identifier initializer targets (`for s.pos = 0; ...`, `for arr[0] = 0; ...`, `for (x) = 0; ...`) and compound-assignment initializers (`for i += 1; ...`) remain ordinary assignments.
    Observable semantics of `for [i,] x in arr`:
    1. The iterable expression `arr` is evaluated **once** before the loop starts.
    2. The iteration count is fixed to `init_len = arr.length()` sampled once at loop entry (elements pushed during the loop are not visited).
    3. Each iteration `i` (`0 <= i < init_len`) indexes the live entry object at index `i`: if the body shrinks `arr` below `init_len`, the next iteration's bounds check traps when `i >= live_len`;
       if the loop exits early via `break` or `return` before reading past `live_len`, no trap occurs.
    4. `#verify` Pion-LLBC lowering (`compiler/src/core/llbc.pion`) hoists `nn = length(arr)` before `LSLoop` while keeping per-iteration `get` inside the loop, matching native/Wasm32 QBE lowering unconditionally for both place and non-place iterables.
  - Error propagation: postfix `expr?` on `Result[T, E]` (enclosing function returns `Result[_, E2]`, applying a single-hop `#into` conversion when `E != E2`) and `Option[T]` (enclosing function returns `Option[_]`)
  - `match scrutinee { Pat [if guard_cond] => expr, ... }` (supports arbitrarily nested tuple, variant, literal, constant, and wildcard patterns such as `Some((a, b))`, `Ok((a, (b, c)))`, `(Some((a, b)), None)`, `Some((1, b))`, `MATCH`, `pkg::MATCH`;
    bare uppercase `NAME` and two-segment `pkg::NAME` without parentheses resolve as package-level constant patterns when not matching an enum variant — for `Option`/`Result` scrutinees variants always apply, for `enum` scrutinees variants take precedence over same-typed unit-enum constants, and for other concrete scrutinees constant patterns are allowed for `Int`/`Int64`/`UInt`/`UInt64`/`Byte`/`Int8`/`Char`/`Bool`/`String`/`StrView`/unit `enum` while `.NAME`, `NAME()`, `A::B::C`, `Double`/`Float`, `TParam` scrutinees, non-scalar constants, or undefined uppercase names fail closed with `E_TYPE_MISMATCH`;
    constant patterns are treated as refutable non-exhaustive literals (compile-time scalar `Int`/`Byte`/`Char`/`Int8` constants and `UInt` constants in `0..=2147483647` — literals, same-scope constant chains, and `Int` expressions over `+`, `-`, `*`, `|`, `&`, `^`, `<<`, `>>`, and unary `-` — defined in the same compilation unit, or same package in whole-package builds, participate in integer switch lowering: dense Native `jtbl` up to span 256 at >=50% density and BST otherwise or on Wasm32, while cross-unit and cross-package constants load their global symbol to preserve unit-stub CAS isolation);
    an integer literal pattern is an optional `-` followed by one integer literal token (`-1`, `- 0x80000000`, `1U`, `-5L`, `0UL`;
    whitespace between the sign and the token does not count, and there is no parenthesized form).
    An unsuffixed literal takes the scrutinee's type (`Int`, `Int64`, `UInt`, `UInt64` or `Int8`).
    The suffixes `L`, `U` and `UL` require an `Int64`, `UInt` and `UInt64` scrutinee respectively (`E_TYPE_MISMATCH` on mismatch).
    The literal must fit that type (§3.1 Literals);
    exhaustive checking required on `enum`, `Bool`, `Option`, `Result`, and tuples;
    irrefutable tuple patterns satisfy exhaustiveness while refutable sub-patterns inside a variant require a fallback arm;
    wildcard `_` allowed;
    guarded arms do not satisfy exhaustiveness on their own, top-level `&&`/`is` bindings in `guard_cond` remain live through the arm body, and failed guards release both guard and pattern bindings cleanly without double-release and fall through to subsequent arms)
  - `return [expr]`, `break`, `continue`. `break` / `continue` are allowed only inside a loop body and leave / continue the innermost loop whose body contains them;
    anywhere else they are `E_TYPE_MISMATCH` ("cannot use `break` outside a loop" / "cannot use `continue` outside a loop"): outside every loop, directly in a `while` condition or a C-style `for` condition or step (also of a nested loop;
    a loop nested inside the condition counts on its own), and inside a closure (which never reaches the loops around it). A C-style `for` `init`, `for ... in` range bounds and the `for x in` iterable are evaluated in the enclosing loop body, so a `break` / `continue` there applies to the enclosing loop.
- Closures: `fn(x : T) -> R { ... }` (parameter types may be omitted only when a concrete expected function type is known from context, including two-pass generic call inference where non-closure arguments unify type parameters before checking unannotated closures;
  otherwise omitted closure parameter types fail closed with `E_TYPE_MISMATCH`;
  a closure is called positionally with every argument, so a labeled (`x~`), optional (`x?`), defaulted (`x : T = d`), `mut` or `into` closure parameter is `E_PARSE`, also in nested closures;
  captures immutable variables by value / biased RC;
  outer `let mut` variables captured by a local non-`spawn` closure are automatically promoted to a shared 1-slot RC heap cell so outer and inner scopes—including nested closures—share live reads and writes with zero manual boxing, while uncaptured `let mut` variables remain zero-overhead stack locals.
  A non-`spawn` local closure that captures neither outer variables nor enclosing type parameters is hoisted to a static immortal singleton per syntactic creation site — zero heap allocation and zero RC traffic, with identical `physical_equal` object identity across evaluations of the same creation site.
  A top-level `let` of function type bound to a closure literal holds that singleton, so every read of it, in its package or an importer's (its `.pionstub` keeps a `fn(_0, ...) { panic() }` shape witness), is RC-free as well.
  This excludes closures whose return type holds an `Option` or `Result` (through tuples and nested function returns), which may be stored through a reabstraction thunk.
  Other runtime top-level roots keep their RC traffic until `pion_enter_mt()` makes them immortal (see `pion_rc_immortalize`).
  Inside `spawn(...)`, capturing any outer `let mut` variable—directly or via a nested closure—remains a compile-time error `E_NOT_SEND`, and only `Send` or `move` captures are allowed.
  A closure's return type never overrides its body type: with an explicit `-> R`, a body whose type is incompatible with `R` is `E_TYPE_MISMATCH` ("closure body type does not match declared return type");
  without one, an expected `(P...) -> R` only refines a compatible body type (`fn(_x) { None }` / `fn(_x) { [] }` / a diverging body take `R`), and an incompatible body keeps its own type so the surrounding `let` / argument / pipe check reports `E_TYPE_MISMATCH` — e.g. `fn(_x) { 7 / 2 }` is `(Int) -> Int`, never `(Int) -> Double`. `R = Unit` keeps the implicit tail discard below.
  When an unannotated closure is immediately invoked (`(fn(...) { ... })(args...)`), the call's expected return type `R` propagates into the closure as its expected return type;
  when an unannotated closure appears in an `if`/`match` branch whose merged branch type is concrete `(P...) -> R`, that concrete return type refines both the closure's inferred type and its tail expression before final validation.
  After contextual and branch refinement, an unannotated closure whose return type still contains an unresolved type inside `Array`, `FixedArray`, `ImmArray`, `Map`, `Channel`, `Mutex`, a generic `struct`/`enum`, or a nested function type `TFn` (or bare unresolved type) — including conservative fail-closed cases such as `let mk = fn() { Map([]) }`, `fn() { [Ok(1), Ok(2)] }`, `fn() { [None, None] }`, `fn() { W::Wv(None) }`, `fn(x : Int) { P::{ a: x, b: None } }`, and `fn() { fn() { None } }` — fails closed with `E_MISSING_TYPE`, whereas top-level or nested `Option`/`Result`/tuple return types whose only unresolved leaves are `Option[_]` or an unconstructed `Result` arm remain allowed and are normalized at coercion sites.)
  Such a closure may be called, captured by another closure, or passed to `Mutex::with_lock` / `Mutex::update` / `FixedArray::makei`:
  the result of every call of it — direct, through a capture, or the callback call inside those builtins whether or not its literal is inlined — is normalized from the closure's own return type to the call site's refined type (an untyped `None` becomes the `null` niche or packed `0` of `Option[String]` / `Option[Int]`), never reinterpreted.
  Used as a value where a function type with a refined return is expected (a parameter, also an erased generic one, a struct field, an annotated `let`, an `Array` element, an `if` / `match` result),
  it is wrapped in a reabstraction thunk `fn(p...) { f(p...) }` of that type, whose call normalizes the result the same way;
  a function value whose return needs no normalization is passed unchanged (`+0 B`).
- Function values: a top-level `fn` (local or `pkg::f`) or static method (`Type::m`, `pkg::Type::m`) without `mut` parameters is a first-class value of type `(P...) -> R`. A generic one is instantiated from the expected function type — a `let` annotation (`let f : (Array[Int]) -> Int = first_of`) or the parameter of a higher-order call (`apply(second_of, ps)`),
  whose type parameters left open are inferred from the call's other arguments, before or after it — and each instance behaves exactly like its direct call: it runs the monomorphized body when the direct call would (flat struct arrays,
  `==`, `Option`, bounds, private cross-package generics), otherwise the polymorphic body with that instance's `%tp_*` object flags (captured in the closure when they are still type parameters of the enclosing generic). An instantiation obeys the same rules as a direct call: trait bounds (`E_TRAIT_NOT_IMPLEMENTED`),
  `==` comparability (`E_TYPE_MISMATCH`), and, when the call fixes it only after the value was passed (directly, as the value of a block / `if` / `match`,
  inside an array / `Option` / tuple / struct field / enum payload, or relayed through generic calls such as `pass(id)`: arguments are type-checked in source order,
  and once the call's type parameters are final each such value is re-instantiated against its own part of the final parameter type),
  the call's final types (`consume(id, 1, true)` with `consume[A, B](f : (A) -> B, a : A, b : B)` is `E_TYPE_MISMATCH`). A closure passes and returns every value as a 64-bit word;
  the thunk converts each to the target's own ABI (`Int`/`UInt` `w`, `Float` `s`, `Double` `d`).
- Callable struct fields: when `d.f(args...)` is called on a `struct` value `d` and no method `Struct::f` exists, if `d` has a field `f` of function type `(P...) -> R`, the compiler loads and invokes the closure directly (methods still take precedence when both exist).
- Leading-dot enum variant inference (`.Variant` / `.Variant(args...)`):
  - In any expression context with a known expected `enum`, `Option[T]`, or `Result[T, E]` type (function/named/optional parameters including `opt? : E` via `opt=.Variant`, `let x : E = .Variant`, return expressions, struct fields, array/tuple elements, `match` arms, and bidirectional `==`/`!=` comparisons `x == .Variant` or `.Variant == x`), `.Variant` / `.Variant(args...)` resolves the variant from the expected type (same-package or cross-package) with zero runtime overhead.
    Without a known enum/Option/Result expected type, it reports `E_TYPE_MISMATCH`.
  - Patterns also accept leading-dot syntax `.Variant` / `.Variant(pats...)` in `match` and `is` (resolving against the scrutinee type).
- Pure compile-time desugared Pion-JSX (`<Tag ... />`, `<Tag ...> ... </Tag>`, `<> ... </>`):
  - Zero new keywords, zero framework coupling, zero VDOM: JSX is desugared purely in the parser into ordinary Pion function calls (`ECall`) and blocks (`EBlock`). Because Pion generics use `[T]`, `<` in primary expression position is unambiguous.
  - Tag name: `Tag` (`EIdent`) or `pkg::Tag` (`EPath`).
  - Attribute forms:
    1. `prop="text"` / `prop="text \{expr}"` -> `prop="text"` (string literal or interpolation)
    2. `prop={expr}` -> `prop=expr` (arbitrary Pion expression; outer JSX parent stack is isolated inside attribute expressions)
    3. `prop=>{ stmts }` -> `prop=fn() { stmts }` (zero-argument closure shorthand for reactive getters and event callbacks)
    4. `prop` (bare attribute) -> `prop=true` (boolean flag)
  - Parent injection (`in={parent}`): if `in={expr}` is written, `expr` is passed as the first positional argument (duplicate `in` is `E_PARSE`);
    otherwise, when nested inside a parent element `<Parent>...</Parent>`, the parent's synthetic child parameter `__jsx_p_N` is injected automatically as the first positional argument (including inside `if`/`for`/`while`/`match`/`{ ... }` blocks in children).
  - Children: non-empty `<Tag ...> children... </Tag>` appends `children=fn(__jsx_p_N) { children... }` as a named argument;
    self-closing `<Tag ... />` or empty `<Tag></Tag>` omits `children`. Fragments `<> ... </>` desugar to `{ ... }` while preserving the enclosing parent stack.
    Mismatched closing tags report `E_PARSE`.
  - `pionc fmt` formats Pion-JSX (nested tags, fragments, self-closing tags, multi-line attributes) deterministically and idempotently without disturbing `<` / `>` / `..<` / `=>` / `->` operators.
- Concurrency (Pion native):
  - `scope(world, fn(s : Scope) -> Unit { spawn(s, fn() -> Unit { ... }) })`
  - `Channel::new(cap)`, `ch.send(v)`, `ch.recv() -> Option[T]`, `ch.close()`
    - Without an element type from context, `Channel::new(cap)` defaults to `Channel[Int]`.
      Sending a non-`Int` value or supplying an incompatible default to `unwrap_or` directly on a receive result reports `E_MISSING_TYPE` unless the channel has an explicit type such as `let ch : Channel[T] = Channel::new(cap)`.
    - `Channel::try_send(v : T) -> Result[Bool, Unit]` never waits for space and follows the same Send and move rules as `send`.
      It returns `Ok(true)` after enqueueing, `Ok(false)` if closed (even when full), and `Err(())` only for an open, full bounded channel.
      `try_send(move x)` consumes `x` even on `Err(())` or `Ok(false)`, dropping the value without returning ownership to the caller.
      This also applies on Wasm32, where `try_send` checks the requested capacity even though `send` can grow the buffer.
      Unbounded channels (`cap <= 0`) grow as needed and never return `Err(())`.
    - `ch.try_recv() -> Result[Option[T], Unit]` and `ch.recv_timeout(ms : Int64)` are unchanged (`Ok(Some(v))`, `Ok(None)` closed & empty, `Err(())` open & empty / timed out). `ch.try_drain(dst : Array[T], max : Int) -> Result[Int, Unit]` is the non-blocking batch form for event loops: under a single channel lock it moves up to `max` buffered values, oldest first, onto the end of `dst` and returns `Ok(n)` (`1 <= n <= max`;
      buffered values are still drained after `close`);
      `Ok(0)` when the channel is open and empty, or when `max <= 0` (returns at once, without taking the lock or looking at `close`);
      `Err(())` only when the channel is closed **and** empty — so unlike `try_recv`, `Err` means "no value will ever arrive" and a drain loop reads `while ch.try_drain(buf, 64) is Ok(n) && n > 0`. Values keep the reference the channel held (no extra RC operations);
      a flat `val struct` array copies the fields out of the boxed value.
      When the drain frees space in a bounded channel, every blocked sender is woken.
      Arity is checked (`E_ARITY_MISMATCH`): `send` and `try_send` each take exactly 1 argument and `try_drain` 2 (`dst` must be `Array[T]` of the channel's element type and `max` an `Int`, else `E_TYPE_MISMATCH`);
      `recv` / `try_recv` / `close` take none (`E_TYPE_MISMATCH`, like other zero-argument built-ins).
  - `Mutex::new(v)`, `m.with_lock(fn(v : T) -> R { ... })` / `m.lock()` + `m.set(v)` + `m.unlock()` / `m.unlock(v)`, `m.update(fn(v : T) -> T { ... })`
    - `m.set(v)` stores `v` (deep-frozen): if the calling thread already holds `m` (via `m.lock()` or `m.with_lock(...)`), it updates the guarded value in place without re-locking;
      otherwise it acquires `m`, swaps in `v`, releases `m`, and drops the previous value outside the lock (so standalone `m.set(v)` is memory-safe and data-race-free, equivalent to `m.update(fn(_) { v })`).
    - `m.unlock(v)` stores `v` (deep-frozen, checked exactly like `m.set(v)`) and releases the lock in one runtime call (`pion_mutex_set_and_unlock`);
      `m.unlock()` only releases it.
      Calling `m.unlock()` or `m.unlock(v)` when the calling thread does not hold `m` traps on both native and Wasm32.
      `m.update(f)` locks, calls `f` on the current value, stores its result (deep-frozen) and unlocks atomically, returning `Unit`.
    - Arity is checked (`E_ARITY_MISMATCH`): `lock()` takes 0 arguments, `unlock` 0 or 1, `set` / `update` / `with_lock` exactly 1; `update` takes a `(T) -> T` function (`E_TYPE_MISMATCH` otherwise).
    - Bare `m.lock()` returns the guarded value directly and is allowed only when `T` is `Send` (e.g. `Int`, `String`, immutable `val struct`, `ImmArray[U]`, `ImmBytes`). Calling `m.lock()` when `T` is non-`Send` (`Array`, `Bytes`, `Map`, a `struct` with `mut` fields, or an unconstrained type parameter `T`) is a compile-time `E_NOT_SEND` error so mutable references cannot escape past `unlock()`;
      use `m.with_lock(fn(v) { ... })` or `m.update(fn(v) { ... })` instead (or store a `Send` payload).
    - `with_lock` releases the lock when its callback returns, so its **return value** must not reach the guarded value.
      The check is by type: a non-`Send` result is `E_NOT_SEND` when it is opaque (a closure, `dyn Trait`, type parameter or `Ptr`, which may capture anything), when `T` itself has an opaque part (e.g. `Mutex[T]` for a type parameter `T`), or when one of its non-`Send` parts has a type that also occurs inside `T` (returning `v`, a container field of `v`, a struct wrapping one — and also `v.copy()` / `v.xs.copy()`, which keep the guarded container's type). Return `Send` data (`v.length()`, a `Send` field, or an immutable snapshot such as `v.to_imm()`) instead;
      non-`Send` values that cannot alias `T` (e.g. a captured `Bytes` next to a `Map[Int, (Int, Int)]`) stay legal.
      Only the return channel is covered: a callback that stores the guarded value (or part of it) into a captured outer container, or a value kept in a container after `set` / `update`, is not tracked by this rule.
    - Bare `lock()` / `unlock()` pairs (on `Send` payloads) are checked by `pionc lint` (`L_MUTEX_LOCK_UNBALANCED`, §5.6) statically within one body: a helper that returns while holding the lock, an `unlock()` / `unlock(v)` when `m` is not held by a bare `lock()` on any reaching path (or is owned by an enclosing `with_lock` / `update`), or a lock released in another function or inside a closure is reported.
  - `AtomicInt::new(v)`, `a.load()`, `a.store(v)`, `a.fetch_add(d)`
- Weak references (`Strong[T]` / `Weak[T]`, single-threaded, 0-byte runtime, Native + Wasm32; layout in §4.1.2). They break the RC cycles of parent links and self-referencing callbacks:
  - `Strong::new(v : T) -> Strong[T]`, `s.get() -> T`, `s.downgrade() -> Weak[T]`, `w.upgrade() -> Option[T]`, `w.is_alive() -> Bool`, `Weak::empty() -> Weak[T]` (a handle that is already dead). `T` is any type and comes from the argument, from the expected type, or from an `as` annotation (`Strong::new(v) as Strong[T]`, `Weak::empty() as Weak[T]`). Arity violations report `E_ARITY_MISMATCH`;
    an unannotated `let w = Weak::empty()` that nothing resolves is `E_MISSING_TYPE`.
  - Copying a `Strong[T]` shares one cell.
    When its last copy goes away, every `Weak[T]` of the cell is dead from then on (`is_alive() == false`, `upgrade() == None`) and the cell's reference to the value is released.
    A value obtained from `get()` / `upgrade()` is an ordinary reference: it keeps the value itself valid, not the `Strong`. `Strong[Option[U]]` holding `None` upgrades to `Some(None)`.
  - **Release points** are the same on every target and optimization level.
    A named local lives to the end of its block or match arm, also across a tail call;
    a function's locals end with the call whether or not it is inlined.
    A temporary or `_` binding lives to the end of its statement;
    in a plain `if` / `while` / `guard` condition it is released before the branch runs, and when `e is P` fails, the temporaries of `e` and everything earlier patterns of the `&&` chain bound are released before the `else` branch runs.
    This covers every value that may keep a `Strong` alive: types that contain one, and closures, `dyn Trait` values and type parameters, which may hide one.
    The step of a C-style `for` still runs before the locals of the body are released.
    In a package that uses the handles or imports one that does, a type argument that may keep a `Strong` alive gets `_ZH` before its tag in the instance name (`observe__mono__ZH_ZD`), so neither a canonical class nor a weak instance of the same name built by another package mixes bodies with and without these release points.
    Packages that neither use the handles nor import a package that does are compiled exactly as if they did not exist;
    `.pionsig`, `.pionstub` and the per-file stubs of incremental builds record the use as a `// @pion-uses-handles <mask>` comment line.
  - Both types are `!Send`, and since every handle of a cell reads the same unsynchronized block, `move` does not lift that (`E_NOT_SEND`):
    - `Channel[T]` and `Mutex[T]` whose `T` contains a handle cannot be written or created, and neither `Channel::send`, `Mutex::new`, `Mutex::set`, `Mutex::unlock(v)` nor a `spawn` capture accepts one;
      private fields of imported types count.
      A top-level `let` (visible to every thread) cannot have a type that contains one.
    - Where the package or one of its dependencies uses the handles, values whose type may hide one (closures, `dyn Trait`, type parameters, and anything containing them) are rejected at the same entries.
      A function value is accepted when its captures are known not to hold a handle: a closure literal, an immutable local bound to one, or a named function;
      this includes `spawn(s, f)`. An element type that inference fills in after a closure captured the container (`let xs = []`) counts as hiding one: annotate it.
      `Mutex::lock` / `with_lock` are rejected for such element types, since they hand out the guarded value for changes in place.
      A `Channel` or `Mutex` of such values may itself be moved, its contents having been checked on the way in.
      `Channel::new` / `Mutex::new` must have a known element type there (`E_MISSING_TYPE` for an unannotated `Mutex::new([])`).
    - **Known gap**: a package that does not use the handles, directly or through its dependencies, may move closures, `dyn Trait` values and type parameters to another thread.
      If another package passes it a value that hides a handle (e.g. a closure capturing a `Weak` given to a helper that `spawn`s it), this is not detected, and using the handle there is a data race.
      The same holds for a top-level `let` whose closure or `dyn Trait` value hides a handle.
    - `ImmArray[Weak[T]]` is legal and `!Send`. The handles are allowed in `#no_io` / `#render_thread` code (no IO, no lock) and forbidden in `#verify` (`E_VERIFY_UNSUPPORTED`). `==` is not defined on them;
      `physical_equal` compares cells (two `downgrade()`s of one `Strong` are identical).
  - `Strong` and `Weak` are not reserved: a package that declares a struct or enum of that name, or imports a package under that alias, gets its own.
- Contracts: `debug_assert(cond, "msg"[,])` (statement or expression position, type `Unit`; optional trailing comma)
- Built-in conversions and helpers:
  - Scientific notation `Double` literals (`1e-9`, `1E9`, `1.797e308`, `1.0e+5`) and `\xHH` raw byte escapes in string literals
  - `Int::to_double() -> Double`, `Int::to_float() -> Float`, `Int::to_uint() -> UInt`, `Int::reinterpret_as_uint() -> UInt`, `Int::abs() -> Int`, `Int64::to_double() -> Double`,
    `Int64::to_uint64() -> UInt64`, `Int64::reinterpret_as_uint64() -> UInt64`, `Int64::abs() -> Int64`, `Double::to_int() -> Int`, `Double::to_int64() -> Int64`, `Double::to_float() -> Float`,
    `Double::to_bits() -> Int64`, `Double::reinterpret_as_int64() -> Int64`, `Double::reinterpret_as_uint64() -> UInt64`, `Double::from_bits(bits : Int64) -> Double`,
    `Double::is_nan() -> Bool` (`x != x`), `Double::is_inf() -> Bool` (`(bits & 0x7fffffffffffffff) == 0x7ff0000000000000`),
    `Double::is_finite() -> Bool` (`(bits & 0x7ff0000000000000) != 0x7ff0000000000000`), `Double::compare(other : Double) -> Int` (total order: `<` → `-1`, `>` → `1`,
    `==` including `-0.0` vs `+0.0` → `0`, `NaN.compare(NaN) == 0`, `NaN.compare(non_nan) == 1`, `non_nan.compare(NaN) == -1`), and `Double` methods `abs()`, `floor()`, `ceil()`, `round()`, `trunc()`,
    `sqrt()` (`=d sqrt`), `cbrt()`, `pow(y)`, `exp()`, `ln()`, `sin()`, `cos()`, `tan()`, `atan2(x)`, `asin()`, `acos()`, `atan()` (all 0-byte runtime;
    direct C `libm` calls on Native and `pion_rt` imports on Wasm32). Built-in primitive methods take precedence over user `impl Trait for Primitive` methods of the same name.
  - Numeric ordering methods on all integer and floating-point types (`Int`, `Int8`, `Int64`, `UInt`, `UInt64`, `Byte`, `Float`, `Double`, 0-byte runtime, Native + Wasm32): `a.min(b) -> Self`, `a.max(b) -> Self`, `a.clamp(lo, hi) -> Self` (propagates `NaN` symmetrically on `Float`/`Double`), and `a.compare(b) -> Int` (overflow-free `-1`/`0`/`1` on integers;
    total order on `Float`/`Double` where `-0.0` vs `+0.0` is `0`, `NaN.compare(NaN) == 0`, `NaN.compare(non_nan) == 1`, `non_nan.compare(NaN) == -1`;
    only `Double::compare` is currently permitted inside `#verify`).
  - Bitwise methods on `Int`, `UInt`, `Int64`, `UInt64` (0-byte runtime;
    native hardware `ror` / `xor -1` / branchless SWAR, Wasm32 native `rotr`/`xor -1`/`clz`/`ctz`/`popcnt`): `lnot() -> Self` (bitwise NOT, 0 args), `rotate_left(n : Int) -> Self` and `rotate_right(n : Int) -> Self` (wrapping `n` modulo bit width `W`, including negative `n`, matching §3.5), `leading_zeros() -> Int`, `trailing_zeros() -> Int`, `count_ones() -> Int` (`clz(0) = ctz(0) = W`, `popcnt(0) = 0`)
  - `Float` (IEEE-754 f32, QBE `s`, C ABI `float`, 0-byte runtime): `Float::from_double(Double)`, `Float::from_int(Int)`, `Float::from_bits(Int)`, and methods `to_double()`, `to_int()`, `to_int64()`, `to_bits()`, `reinterpret_as_int()`, `reinterpret_as_uint()`, `is_nan()` (`x != x`), `is_inf()` (`(bits & 0x7fffffff) == 0x7f800000`), `is_finite()` (`(bits & 0x7f800000) != 0x7f800000`), `abs()`, `sqrt()` (direct QBE `=s sqrt` / Wasm `f32.sqrt`), `cbrt()`, `pow(y)`, `exp()`, `ln()`, `sin()`, `cos()`, `tan()`, `atan2(x)`, `asin()`, `acos()`, `atan()`, `floor()`, `ceil()`, `round()`, `trunc()`, `to_string()`
  - `UInt` / `UInt64` (unsigned 32/64-bit, QBE `w`/`l` with `udiv`/`urem`/`shr`/`cult*`/`cule*`/`cugt*`/`cuge*`, 0-byte runtime): `UInt` methods `to_int()`, `reinterpret_as_int()`, `to_int64()`, `to_uint64()`, `to_double()`, `to_float()`, `reinterpret_as_float()`, `to_string([radix=<Int>])`;
    `UInt64` methods `to_int()`, `to_uint()`, `to_int64()`, `reinterpret_as_int64()`, `to_double()`, `reinterpret_as_double()`, `to_string([radix=<Int>])`, and `mul_hi(other : UInt64) -> UInt64` (unsigned 64×64→128-bit high half `floor((self * other) / 2^64)`;
    lowers to a single QBE `=l umulh` instruction — ARM64 `umulh`, x86_64 `mulq`, RV64 `mulhu` — on Native and zero-import pure 32×32 arithmetic on Wasm32)
  - Integer radix formatting (`Int`, `Int64`, `UInt`, `UInt64`, `Int8`, 0-byte runtime): `.to_string(radix=<Int>)` (or shorthand `.to_string(radix~)`) formats signed (`Int`, `Int64`, `Int8`) and unsigned (`UInt`, `UInt64`) integers in lowercase base `2..=36` (panicking at runtime if `radix < 2 || radix > 36`);
    lowers lazily to a QBE helper `$__pion_int_to_str_radix` (Native + Wasm32 parity, omitted when unused;
    module-local, or `weak` like the `vmap` helpers in native multi-package and per-unit builds, §4.1). Only the labeled argument `radix=<Int>` is accepted;
    positional arguments, unknown labels, `radix?=`, non-`Int` values, or extra arguments are rejected at compile time.
  - `FixedArray[T]` is a distinct fixed-length type that adds zero bytes of runtime code.
    On 64-bit native targets it shares the heap layout of `Array[T]`: a 32-byte `PionArray` header whose data pointer addresses inline storage for small arrays or a separate heap buffer for larger arrays.
    For a known length, prefer `Array::make(n, init)` or `FixedArray::make(n, init)` with indexed writes over `Array::with_capacity(n)` with repeated `push` calls.
    - Fixed-array operations: `FixedArray::make(len, init)`, `FixedArray::makei(len, f)`, `FixedArray::from_array(a)`, `[...]` when expected type is `FixedArray[T]`, indexing `a[i]` / `a[i] = v` / compound assign, `length()`, `contains(v)`, `index_of(v) -> Option[Int]`, `fill(v)`, `copy()`, `blit_to(dst, len~, src_offset~=0, dst_offset~=0)`, `for [i,] x in a`, and `array_data_ptr(a)` / `fixed_array_data_ptr(a)`
  - `ImmArray[T]` (shallowly immutable `Send` sequence type backed by `PionArray`, distinct from `Array[T]` / `FixedArray[T]`, 0-byte runtime): `ImmArray::new()`, `ImmArray::make(n, val)`, `ImmArray::from_array(a)` / `a.to_imm()` (on `Array[T]` and `FixedArray[T]`;
    allocates an independent backing buffer via `pion_arr_copy` with RC retain so subsequent mutation of `a` never aliases `ImmArray`;
    note immutability is shallow: slots and length cannot be mutated through `ImmArray`, while if `T` itself is a mutable type such as `Array[Int]`, `from_array`/`to_imm` share element references and `ImmArray[T]` is `!Send` so it cannot cross threads), `a.take_imm()` (on `Array[T]`;
    `pion_arr_take_imm` — deterministically resets `a.length() == 0` on all arrays and targets, stealing `a`'s backing buffer in O(1) without copying or element RC churn on native when `a` is uniquely owned on the current thread (`owner_tid == cur_tid`, `local_rc == 1`, `shared_rc == 0`, neither `FROZEN` nor `IMMORTAL`, `len > 0`), not heavily over-allocated (`!(cap > 64 && cap > 2 * len)`) and holding a separate buffer (an array whose at most 456 bytes of elements are inline is copied), and falling back to `pion_arr_copy` + `pion_arr_clear` otherwise;
    any raw `Ptr` previously obtained from `array_data_ptr(a)` must not be written after `take_imm()` as the backing buffer may now be owned by the returned `ImmArray`), `[...]` literal when expected type is `ImmArray[T]` (constant scalar/`String` literals and top-level `const` `ImmArray`/`ImmBytes` materialize as static immortal descriptors in `.rodata`/relocatable data with zero runtime allocation;
    non-constant literals perform a single allocation with zero extra copy), read-only indexing `xs[i]` (bounds-checked), `length()`, `is_empty()`, `contains(v)`, `index_of(v) -> Option[Int]`, `copy()` (O(1) RC retain returning the same immutable buffer), `to_array()` (independent mutable shallow copy via `pion_arr_copy`), `for [i,] x in xs`, and element-wise `==` / `!=` whenever `T` is value-comparable.
    All in-place mutation (`push`, `pop`, `remove`, `insert`, `set`, `clear`, `reverse`, `sort`, `swap`, `xs[i] = v`, `xs[i] += v`, `mut xs[i]`), writable `array_data_ptr(xs)` / `fixed_array_data_ptr(xs)`, and implicit conversion to/from `Array[T]` are compile-time errors.
    `ImmArray[T]` is `Send` iff `T : Send` (so `val struct` may hold `ImmArray[T]` when `T : Send`), and deep-freezes recursively on cross-thread transfer (`spawn`, `Channel::send`, `Mutex::new`/`set`).
  - `arr.remove(i : Int) -> T`, `arr.insert(i : Int, v : T) -> Unit`, and `arr.index_of(v : T) -> Option[Int]` (compiler-emitted inline/on-demand helpers, `libpionrt.a +0 B`, Native == Wasm32 parity;
    rejected in Lean 4 extraction with `E_EXTRACT_UNSUPPORTED`, along with `ImmArray::contains`): `remove(i)` checks `0 <= i < len` (`pion_panic_oob`), shifts `[i+1 .. len)` left by one slot with zero RC churn, decrements `len`, and returns the removed element;
    `insert(i, v)` evaluates arguments left-to-right, checks `0 <= i <= len` (`pion_panic_oob` before mutating or freezing `v`), grows capacity as needed, deep-freezes `v` when `arr` is frozen, shifts `[i .. len)` right by one slot, and stores `v` at `i` (supports empty-array element-type inference `let a = []; a.insert(0, x)`);
    `index_of(v)` (also on `FixedArray[T]` and `ImmArray[T]`;
    strictly 1 argument, rejected with `E_VERIFY_UNSUPPORTED` inside `#verify` for floating-point or custom `impl Eq` element types matching `contains`) requires value-comparable `T` (`eq_comparable`), uses `T`'s `==` (including custom `impl Eq`), and returns unboxed `Some(first_index)` or `None`.
  - `arr.swap(i : Int, j : Int) -> Unit` on `Array[T]` and `FixedArray[T]`: inline bounds checks (`pion_panic_oob`) and an in-place exchange of the two elements' storage — two 64-bit data slots, two bytes for compact `Bool`/`Byte` arrays, or every 8-byte field slot of a flat POD struct element (`elem_stride` 16/24/32);
    both sides are loaded before either store, so `i == j` is a no-op (element ownership stays in the array: no RC traffic, 0 runtime bytes)
  - `arr.extend(other : Array[T]) -> Unit` on `Array[T]` (not `FixedArray[T]` / `ImmArray[T]`): appends all elements of `other` to `arr` in one capacity reservation + bulk `memcpy` (retaining and, when `arr` is frozen, deep-freezing object elements across generic, compact, and flat-struct layouts;
    self-aliasing `a.extend(a)` is well-defined and doubles `a`;
    in `#verify`, requires `Copy` element type and extracts to `Pion.Array.extend`)
  - `Map::clear() -> Unit` (`pion_map_clear`)
  - `ignore(x : T) -> Unit` (releases non-borrowed heap value, 0-byte runtime)
  - `black_box[T](x : T) -> T` (built-in optimization barrier for benchmarks;
    shadowed by a user-defined `fn black_box` exactly like `physical_equal`;
    exactly 1 positional argument, otherwise `E_ARITY_MISMATCH` / `E_TYPE_MISMATCH` for a named argument;
    rejected in `#verify` with `E_VERIFY_UNSUPPORTED`):
    - Native lowering: a call to one of four module-local (non-exported, so multi-package builds never collide and `libpionrt.a` gains 0 bytes) identity functions, one per QBE register class — `function w $__pion_bb_w(w %x)`, `l $__pion_bb_l`, `s $__pion_bb_s`, `d $__pion_bb_d` (each `@start ret %x`), emitted only when used.
      Floats stay in the float register bank.
      `Unit`/`Never` arguments are evaluated and yield `0` with no call;
      `val struct`, tuples and `StrView` pass their stack-slot address (`l`);
      RC objects are passed through owned with **zero extra RC operations**.
    - Wasm32 lowering: the `__pion_bb_{w,l,s,d}` helpers become an opaque store + load of the value through a reserved 8-byte sink slot in exported linear memory (`__pion_slab_ctl + 88`), which `wasm-opt -Oz` and V8 cannot dead-code-eliminate or constant-fold.
  - `physical_equal[T](a : T, b : T) -> Bool` (built-in, shadowed by any package-level function, extern function, function-typed top-level `let`, or callable function-typed local binding of the same name;
    non-callable bindings do not shadow calls, matching Pion's standard call resolution;
    strictly 2 positional arguments, Native + Wasm32, 0-byte runtime;
    forbidden in `#verify` / `extract-lean` with `E_VERIFY_UNSUPPORTED` / `E_EXTRACT_UNSUPPORTED`): evaluates `a` then `b` left-to-right (preserving side effects, including `Unit`, and releasing owned left temporaries on early exit in `b`) and compares representation identity:
    - Heap reference types (plain `struct`, `> 8 B` or RC-bearing `val struct`, boxed `enum`, `Array`, `FixedArray`, `ImmArray`, `Map`, `Bytes`, `StringBuilder`, `> 8 B` or RC-bearing tuples, closures, `Channel`, `Mutex`, `AtomicInt`, `dyn Trait`, boxed `Result`): compares underlying object pointer identity (`true` for aliases of the same allocation, `false` for distinct allocations;
      for non-`spawn` local closures that capture neither outer variables nor enclosing type parameters, each syntactic creation site is hoisted to a static immortal singleton, so repeated evaluations of the same creation site return `true` while distinct anonymous closure sites return `false`). For named function values with zero captured `%tp_*` flags (top-level functions, inherent static methods, `extern "C"` functions, and polymorphic generic instantiations), each compilation unit emits a deduplicated static immortal closure header (`PION_FLAG_NAMED_FN = 0x8000` -> `flags = 0x8003`) storing the canonical target function symbol at payload offset `+8` (for a capture-free value of a private generic, its one `$__pion_fnid_<symbol>` identity, as "Monomorphization limits" describes);
      `physical_equal` (for `TFn` and polymorphic `TParam`) compares pointers first and falls back to comparing the `+8` canonical target when both operands carry `PION_FLAG_NAMED_FN`,
      so references to the same non-generic function, inherent method, `extern "C"` function, or polymorphic generic instantiation compare `true` both within and across packages/units on Native and Wasm32,
      while distinct named functions (even with identical bodies) and distinct anonymous closures remain `false` (a monomorphized generic instantiation is one shared `weak` definition in Native and Wasm32 multi-package and per-unit builds, so its references compare `true` across packages and units there too, and within the same unit elsewhere,
      and `%tp_*`-capturing generic closures allocate per evaluation). Because plain `struct`s (without `val`) are always stored by heap object pointer in `Array[S]` / `FixedArray[S]` / `ImmArray[S]` regardless of field count or whether any field is `mut`,
      `physical_equal(es[0], es[0])` and `let x = es[0]; physical_equal(es[0], x)` are always `true` (consistent across dev/`--release`, Native/Wasm32, `unit_mode`, mono/poly, and cross-package boundaries).
    - `Option[T]` and `Result[T, E]`: for boxed `Option` (e.g. `Option[Int64]`, `Option[Double]`, `Option[NicheEnum]`, `Option[PackedVal5..8B]`) and boxed `Result` (when either `T` or `E` is >32-bit or an RC object), two independent `Some(v)` / `Ok(v)` / `Err(e)` allocations are `false`, while two boxed `None` values in the same compilation unit reuse the static `None` object (`true`);
      for null-niche `Option[Struct]` / pointer-niche `Option`, compares the inner object pointer (`None` is `0`);
      for unboxed 64-bit packed `Option[S32]` (`Unit`/`Bool`/`Byte`/`Int8`/`Int`/`UInt`/`Char`/`Float` and `<= 4 B` packed `val struct`s / packed tuples,
      encoded as `0L` for `None` and `(1L << 32) | u32_bits(v)` for `Some(v)`), niche `Option[UnitEnum]` (`0L` for `None`, `1..=N` for `Some`),
      and unboxed 64-bit packed `Result[S32, E32]` (when both `T` and `E` are `<= 32`-bit non-object scalars, `UnitEnum`, or `<= 4 B` packed `val struct`s / packed tuples,
      encoded as `u32_bits(v)` for `Ok(v)` and `(1L << 32) | u32_bits(e)` for `Err(e)`), compares the unboxed 64-bit immediate bitwise (`Some(7)` vs `Some(7)` is `true`,
      `Some(NodeId::{ id: 0 })` is distinct from `None`, `Ok(7)` vs `Ok(7)` is `true`, `Err(Mode::A)` vs `Err(Mode::A)` is `true`,
      and `Option[Float]` / `Option[PackedFloatVal]` distinguishes `+0.0f` vs `-0.0f` bitwise).
    - 2-variant null-niche `enum` (`NicheEnum`, `pionc-v0.23`): the unit variant is encoded as `0` (`physical_equal(Leaf, Leaf)` is `true`, `physical_equal(Leaf, Node(...))` is `false`), while payload variants compare by heap/static object pointer identity (`physical_equal(On(true), On(true))` is `true` within the same compilation unit — matching boxed `None`;
      separate compilation units emit private static objects whose pointer identity is not guaranteed equal — and two distinct `Node(...)` heap allocations are `false`).
    - Unboxed payload-less `enum` (`Mode::A`): compares immediate tag values (`true` when equal).
    - Value types (`val struct` and `Tuple`): **identity is unspecified** (`val struct` and `Tuple` are pure values without guaranteed heap object identity;
      callers must use `==` / `!=` for value equality rather than relying on `physical_equal` to equate or distinguish two value-type instances across representations or compiler versions). Implementation note (`pionc-v0.41`): `<= 8 B` pure-scalar `val struct`s and pure-scalar tuples are register-packed into a canonical zero-padded 64-bit `l` register (`physical_equal` compares their canonical 64-bit packed bits via `ceql`), whereas non-packed `val struct`s (`> 8 B` or RC-bearing) currently compare by materialized heap-box pointer (`let x = a[0]; physical_equal(x, x)` is `true` while `physical_equal(a[0], a[0])` is `false` on flat-stored array elements);
      plain `struct`s (without `val`) retain guaranteed heap-pointer identity above.
    - Scalars: bitwise equality at ABI width (`Int`/`UInt` 32-bit `ceqw`;
      `Int64`/`UInt64`/`Byte`/`Int8`/`Bool`/`Char`/`Ptr` 64-bit `ceql`;
      `Double`/`Float` bitwise cast then `ceql`/`ceqw`, so `+0.0`/`-0.0` is `false`, identical-bit-pattern `NaN` is `true`, distinct-payload `NaN` is `false`);
      `Unit` is always `true`;
      whether constant `String`, `ImmArray`, or `ImmBytes` literals share static immortal storage is implementation-unspecified.
  - `s.to_int() -> Option[Int]`, `s.to_int64() -> Option[Int64]`, `s.to_double() -> Option[Double]` on `String` (`None` on any malformed or out-of-range input; no exceptions, no partial parses)
  - `o.is_some()`, `o.is_none()`, `o.unwrap_or(default)` on `Option[T]`
  - `r.is_ok()`, `r.is_err()`, `r.unwrap_or(default)` on `Result[T, E]`
  - **Compile-time builtins** `include_str`, `include_bytes`, `pkg_version`, `build_define`: builtins like `black_box` (a package-level function, extern function, function-typed top-level `let` or callable local binding of the same name shadows them, and the call is then that ordinary call;
    a bare builtin name is no value). A call may only be the whole initializer of a top-level, non-`#thread_local` `let`, whose declared type must be exactly the builtin's result type, with no implicit conversion (`dyn Trait` boxing included;
    anything else is `E_TYPE_MISMATCH` on the `let`): `let HELP : String = include_str("help.txt")`, `let LOGO : ImmBytes = include_bytes("logo.png")`, `let VERSION : String = pkg_version()`, `let SHA : Option[String] = build_define("GIT_SHA")`.
    Anywhere else (a function or method body, generic or not, a closure, a default argument, a `#json(default = ...)`, a local `let`, a larger expression such as `pkg_version() + "x"`, a `#thread_local` `let`) it is `E_EMBED_CONTEXT`, with a fix-it naming the `let` to declare.
    Such a `let` written without its type (`let V = pkg_version()`) is `E_MISSING_TYPE`, whose fix-it names the builtin's result type.
    A trait method parameter takes no default (`E_TRAIT_METHOD_SIGNATURE` at the trait declaration) and a closure parameter none (`E_PARSE`), so a builtin call cannot hide in a default that is never checked or evaluated.
    The value is supplied by `pionc` at compile time as static immortal read-only data of that `let` (`libpionrt.a` +0 B, no initializer runs);
    all code reads it through the `let`, dependents through its symbol (a package that writes a non-empty `.pionstub` writes such a `let` there as `= panic()`, never the call or the value;
    a small generic-only package's empty stub makes dependents type-check its sources, still reading the value through the symbol), so generic code, default arguments and closures of any package may use the `let` freely:
    - `include_str("rel/path") -> String`: the file's contents, which must be valid UTF-8 (`E_EMBED_INVALID_UTF8`; use `include_bytes` for binary data); a string literal.
    - `include_bytes("rel/path") -> ImmBytes`: the file's bytes in a static immortal `PionBytes` (the §4.1 layout: tag `2`, flags `11`;
      one object per content per compilation unit, so every evaluation in a unit returns the same object). Files of 4,096 bytes or more bypass the QBE text: the object's words are the data symbol `$pion_embed_<sha256>` (the bytes followed by one NUL), which Native links from a data-only object built once per content, target and compiler ABI (`obj/` CAS entry, built by QBE from a single quoted data item;
      a blob no live code references is dropped by the linker's section GC, checked by `tests/e2e/embed_build_info` on macOS, Linux and Windows) and Wasm32 writes into the data segment as one raw item.
      An `extern "C"` declaration binding a `pion_embed_<sha256>` symbol itself is FFI and as unchecked as any other `extern` binding.
      `build --emit-ssa|--emit-asm|--emit-obj|--emit-staticlib|--emit-cdylib` keep every blob in the QBE text so those outputs stay self-contained.
      Both paths read back the same bytes.
    - Paths: a string literal using `/` separators, relative to the directory of the calling source file (`run -e` / `run -` code: the working directory). It must stay inside the package root (the directory holding the package's `pion.toml`;
      for a manifest-less build the target directory, a single target file's directory, or the working directory for `-e` / stdin), both lexically and after resolving symbolic links.
      Empty, NUL-holding or `\`-separated paths are `E_EMBED_PATH`;
      absolute (`/x`, `//server/share/x`, `C:/x`) and drive-relative (`C:x`) paths, `..` that leaves the root and links that point outside it are `E_EMBED_ESCAPE`;
      a missing file or a symbolic-link loop is `E_EMBED_NOT_FOUND`;
      a directory, FIFO, device or unreadable file is `E_EMBED_NOT_FILE`;
      a file over 16 MiB (`include_str`) or 256 MiB (`include_bytes`) is `E_EMBED_TOO_LARGE`, decided from its size before it is read (a file that grows past the limit while it is read is reported the same way).
      The path checks explain a problem early;
      the deciding checks (type, final path below the root, size) are made on the file as opened, which is the one read (`pion_cli_embed_read`, §4.2), so a path replaced between the checks and the open is refused too.
    - `pkg_version() -> String`: the `[package] version` of the calling package's `pion.toml` (`E_EMBED_NO_VERSION` without one, e.g. a manifest-less build or `run -e`).
      That is the package whose source writes the call, never the executable being built: a library's `pkg_version()` is the library's version, so an executable's version is read in the executable's package (`let VERSION : String = pkg_version()`, as `pionc init --template cli` writes it) and passed to its libraries as an argument.
    - `build_define("KEY") -> Option[String]`: `Some(value)` for `pionc build|run|test -D KEY=VALUE`, else `None`. `KEY` must match `[A-Za-z_][A-Za-z0-9_]*`. Defines are global to the invocation.
    - The argument must be a single string literal (none for `pkg_version`): anything else, including a nested builtin call, is `E_EMBED_ARG`, and nothing of that call is resolved.
      All are ordinary diagnostics (§5.1) at the builtin's name, with a fix-it.
    - Resolution: the type checker records each accepted call (kind, literal, call span);
      after type checking, `pionc build|run|test|bench|check|lint` and `check --server` resolve the package's calls (reading each file once through `pion_cli_embed_read`, the manifest version and the `-D` set) into a table keyed by call span that lowering receives as a parameter, reporting every problem as a diagnostic at the call.
      In `compiler/src/cli` every type check goes through one function, `drv_tc`, which resolves and merges these diagnostics, so every command reports the same ones (`scripts/check-invariants.sh` fails on a type check outside it).
      Each resolution reads a file once, through that one entry, and its bytes are what that compilation uses (lowering, blob objects, other threads and worker processes receive them, never a path).
      A package can be resolved more than once in one command, each time through the same entry, and only one resolution's result is used for its artifacts: a worker process that finds a cold package must move from `K0` to `K1` (exit 87) makes the parent resolve it again and dispatch it with that resolution, whose bytes and `K1` come from the same read;
      `lint` resolves a package's production files again in its test view.
      A failed resolution never crosses a thread or process boundary: whoever resolved it reports the package.
      `check --server` resolves the dependencies' calls when it starts and on `reload`, and the checked package's calls on every request.
      `pionc fmt|query|doc|emit-sig|extract-lean` resolve nothing.
      No table or embedded content outlives the package compilation or the server request that resolved it.
- Operators: `+`, `-`, `*`, `/`, `%`, `==`, `!=`, `<`, `<=`, `>`, `>=`, `&&`, `||`, `!`, `&`, `|`, `^`, `<<`, `>>`, unary `-`, range `..` / `..<` / `..=`, pipe `|>`, pattern test `is`, compound assign `+=`/`-=`/`*=`/`/=`/`%=`/`&=`/`|=`/`^=`/`<<=`/`>>=`, postfix `?`.
- Equality & built-in `Eq` bound: `==` / `!=` compare by value and are defined on `Int`, `Int64`, `UInt`, `UInt64`, `Double`, `Float`, `Bool`, `Byte`, `Int8`, `Char`, `String` (content), `StrView` (content), `Bytes` (length + byte content;
  capacity is ignored), `BytesView` (length + content of the viewed range, regardless of owner or offset;
  neither is ordered or a `Map` key), `Ptr` (address), `Unit`, `Option[T]` (all layouts: pointer-niche, unboxed unit-enum niche, and boxed), `Result[T, E]`, tuples `(T1, ..., Tn)`, `ImmArray[T]`, `Array[T]`, `FixedArray[T]` (element-wise whenever element/component types are value-comparable), `#derive(Eq)` structs/enums, payload-less `enum`s (every variant has no fields;
  compared by variant tag, also across packages, unless overridden by a custom `impl Eq`), and nominal `struct`/`enum` types with a built-in `impl Eq`.
  - **Custom built-in `impl Eq`**: when a package does not declare a custom `trait Eq` anywhere in the package (anti-hijacking), `[pub] impl Eq for Target { fn equal(a : Target, b : Target) -> Bool { ... } }` and generic `[pub] impl[T1, T2 : Eq, ...] Eq for S[T1, T2, ...] { fn equal(a : S[T1, T2, ...], b : S[T1, T2, ...]) -> Bool { ... } }` register a built-in `@builtin:Eq` implementation keyed by `(decl_pkg_id, @builtin:Eq, canonical_target_nominal_type)` with a dedicated internal symbol (`$pion_<pkg>builtin_eq_<Target>`, never colliding with inherent `Target::equal` or user-trait `equal`, and never hijacked by downstream custom `trait Eq`). Orphan rule & uniqueness: `Target` must be a nominal `struct` or `enum` defined in the current package (external types and built-ins are rejected);
    combining `#derive(Eq)` and `impl Eq`, duplicate `impl Eq` across files, partial specialization, duplicate/unbound type parameters, extra/missing methods, `mut`/labeled/default/generic parameters on `equal`, or mismatched parameter/return types are compile-time errors.
    Each generic `impl Eq` distinguishes header bounds from body obligations: only type parameters bounded by `Eq` in the `impl` header require `Eq` on instantiation (so `impl[T] Eq for Wrap[T]` using `physical_equal` accepts non-`Eq` `T` such as closures, while `impl[T : Eq] Eq for Box[T]` rejects non-`Eq` `T` even across multi-layer generic forwarding without `==` in the caller), and comparing an unbounded `impl` type parameter with `==`/`!=` in the `equal` body is a compile-time error.
    `!=` is always a single negated call `!equal(lhs, rhs)` (evaluating both operands once);
    custom `impl Eq` takes precedence over default payload-less enum tag comparison and `#derive(Eq)` field/element comparisons across `Option` (including niche layouts), `Result`, tuples,
    `Array`/`FixedArray`/`ImmArray` (including flat POD struct arrays), `contains`, and monomorphized `[T : Eq]`. Pointer-identity self-comparison shortcuts are disabled for any type that transitively contains `Double`,
    `Float`, a custom `impl Eq`, or an uninstantiated type parameter `T` (preserving both IEEE-754 `NaN != NaN` and non-reflexive or side-effecting custom `equal`),
    and container comparisons retain elements / re-read array headers across custom `equal` calls (for memory safety, if a custom `equal` mutates either array's length during `Array == Array`,
    lengths are re-read each iteration and comparison returns `false` if they no longer match). Generic `impl Eq` propagates across packages for monomorphization and CAS invalidation (`pionc-v0.23`).
  - Recursive `#derive(Eq)` types are permitted when every closed cycle traverses only immutable edges (e.g. `enum List[T]` and `Array[List[Int]]`), while cycles traversing a mutable edge (`Array`, `FixedArray`, or a `mut` struct field) are rejected at compile time;
    non-regular polymorphic recursive types whose type arguments grow strictly along recursive instantiations (e.g. `enum Nest[T] { End; More(Nest[Option[T]]) }`,
    which would require an infinite family of monomorphized equality helpers) are rejected at compile time with `E_TYPE_MISMATCH`, whereas regular recursive types (`enum List[T]`),
    finite instantiation graphs (such as `enum Delay[A, B] { End(A, B); Next(Delay[Option[B], Option[Int]]) }`, `enum Reset[T] { End(T); Next(Reset[Option[Int]]) }`,
    and `Box[Wide]` containing `Box[Option[Int]]`), and arbitrarily deep finite acyclic chains are supported (subject to call-stack depth at runtime). In generic signatures,
    when a package does not declare a custom `trait Eq`, the bound `[T : Eq]` resolves to the built-in value-equality bound (canonicalized at declaration time so a downstream package's custom `trait Eq` never hijacks it,
    and checked at every call site via value-comparability even if the callee body does not use `==`);
    when a package declares its own `trait Eq`, `[T : Eq]` resolves to that package's trait as usual.
    Generic `T` compared with `==`/`!=` (with or without `[T : Eq]`) is checked at every instantiation and monomorphized.
    On non-`#derive(Eq)` / non-`impl Eq` `struct`, non-`#derive(Eq)` / non-`impl Eq` payload-carrying `enum`, `Map`, closures, and types with mutable equality cycles, `==` / `!=` are a compile-time error (`E_TYPE_MISMATCH`) — there is no implicit pointer-identity comparison (use `physical_equal(a, b)` for explicit identity).
- Ordering & generic operator instantiation constraints:
  - Unary `-` requires a numeric type (`Int`, `Int64`, `UInt`, `UInt64`, `Double`, `Float`, `Byte`, `Int8`);
    non-numeric operands (including `String`, `Bool`, structs, enums, containers, `Unit`) are rejected with `E_TYPE_MISMATCH`.
  - Ordering operators `<`, `<=`, `>`, `>=` are defined only on numeric types, `Bool`, `Char`, `String`, `StrView`, and unboxed payload-less `enum`s (compared by variant tag, including across packages);
    structs, tuples, payload-carrying enums, `Option`, `Result`, `Array`, `Map`, and other reference types are rejected with `E_TYPE_MISMATCH` (no implicit pointer-order comparison).
  - Generic type parameters `T` used with operators record per-function instantiation constraints (`num` for unary `-` and binary `-`/`*`/`/`/`%` and `-=`/`*=`/`/=`: numeric types;
    `add` for `+` and `+=`: numeric types or `String`;
    `int` for `&`/`|`/`^`/`<<`/`>>` and `%=`/`&=`/`|=`/`^=`/`<<=`/`>>=`: integer types `Int`/`Int64`/`UInt`/`UInt64`/`Byte`/`Int8`;
    `ord` for `<`/`<=`/`>`/`>=`: ordered types above). Constraints propagate transitively across arbitrarily deep generic call chains and across packages (including private generic helpers);
    any concrete instantiation that violates a constraint is rejected at the call site with `E_TYPE_MISMATCH`, and valid instantiations are monomorphized so every concrete type uses its exact native/Wasm32 ABI and semantics.
  - Generic call-site polymorphic recursion: before propagating generic obligations, the type checker builds a deterministic type-parameter flow graph over recorded generic call sites whose vertices are `(declaration_identity, type_parameter)` pairs (distinguishing identically named parameters across distinct declarations).
    Forwarding a type parameter unchanged has edge weight `0`, passing a type argument that wraps a caller type parameter inside any type constructor has edge weight `1`, and resetting to a concrete type emits no edge.
    An iterative Tarjan SCC pass over the graph (collecting the type parameters of one type argument still recurses over that type's nesting) rejects any strongly connected component containing a weight-`1` edge with `E_TYPE_MISMATCH` at the first relevant growing call site (with a concrete fix-it and no automatic edit), skips fixed-point obligation expansion for the package, and prevents code generation.
    Incremental builds keep the graph complete: a unit declaring a generic function, generic method or generic `impl` carries a `#generic-body` signature row (a known meta row, outside `sigs_hash`), and the package summary lists those units.
    A package without a bodied C export that has such units reuses cached units only for an input set recorded as having passed a complete type check: the ordered paths and position-aware generic-body digests of its generic units under the whole package `sigs_hash` (a `tcset` record in the `fsum:` domain).
    Otherwise it type-checks the whole package first and records the set;
    a hit still type-checks changed units before emitting their objects, and a package with a bodied C export always uses its whole-package source record instead.
    Because a unit that instantiates a generic carries that generic's body in its own object while `sigs_hash` holds no bodies, every unit object key of such a package also combines, under `sigs_hash` and beneath the entry and init-symbol tags, the ordered paths of its generic units with each one's generic-body digest.
    The digest (`#generic-body v1 <digest>` row, recorded in the package summary) hashes the stub text of that file's generic functions and generic or generic-method `impl`s, bodies included, with the lines code generation writes from them (`panic`/`abort`/`debug_assert`, default arguments, `#verify` arithmetic checks, generic function and method declarations and the closures inside them) and without the file path.
    Editing a generic body or moving such a line re-emits the package's units;
    editing non-generic code, even in a file that declares generics, re-emits only that unit;
    a package without generic bodies keeps its keys unchanged.
    When recompiling a caller, the compiler reads the original source of its package’s generic units to preserve these positions, even when the units themselves need no new type check.
    That check of the changed units also checks the generic function, method and `impl` bodies of every unchanged unit, and no other body of it:
    a changed unit that instantiates one needs the method resolutions and types recorded from that body.
    CPU and allocation profiles share release SSA and object keys and regenerate missing symbol sidecars on first use.
    Only RC instrumentation disables inline reference counting and keys generic units by source hash instead.
    The generic type-check record keeps the body digests in every build.
    Both keys fall back to the unit source hash for a missing digest.
    Regular generic recursion, type-parameter permutations, acyclic wrapping across distinct declarations, and finite constant/delayed resets remain allowed.
    This check covers resolved generic function, static-method, inherent-method, and function-value instantiations recorded in the package's generic call-site table;
    dynamic/indirect runtime calls and generic `impl`-header methods without method-level type parameters are outside this call-site graph.
- Must-use `Result` & `-> Unit` implicit tail discard: when a function, closure, block, `if`, or `match` arm expects `Unit`, a non-`Result` tail expression is implicitly discarded (with RC release for heap values) so builder chains and side-effect calls do not require `let _ = ...`. An expression statement whose type is `Result[T, E]` and whose value is discarded — any non-tail statement of a block, or the tail statement of a `-> Unit` body, loop, or `test` body — is still a compile-time error (`E_UNHANDLED_RESULT`, fix-it "handle the Result with `match`, `?`, or explicitly discard with `let _ = ...`"). `let _ = expr` discards explicitly;
  a block's tail value returned to a non-`Unit` function or branch is not discarded.
- A block or list that requires `}`, `)` or `]` must close explicitly, even after a trailing separator.
  At end of file the parser reports `E_PARSE` for the innermost missing delimiter unless another `E_PARSE` already covers that position.
  After an earlier parse error, the parser reports a missing delimiter at end of file only if the source still has an unmatched opening delimiter of that kind.
- Nesting budget: the parser recurses at most 256 units deep in one file (`PARSE_NEST_LIMIT`, `compiler/src/core/parser.pion`).
  The budget limits the depth of the parser's recursion, not the height of the tree it builds, since chains on an explicit stack can still build tall trees.
  A unit is one open level of: a binary expression entered recursively (a call argument, a collection or struct literal element, an index, a condition, a `match` scrutinee or arm, an interpolation), a prefix operator (`-`, `!`, `move`, `&`), a block (a function, closure, `if`/`else` or loop body, a braced `match` arm body, a block expression), a JSX element, a type expression (each type argument, tuple element, function parameter or result) or a pattern (each sub-pattern).
  The parser reads chains in a loop, so the length of a chain needs no extra recursion budget.
  This covers `a + b + c ...` (any binary operator), `1 + (1 + (...))` (parenthesized operands on the parser's explicit operator stack), `a |> f |> g ...`, `a.f().g()...` and `if .. else if .. else if ..`.
  The limit is about three times the deepest of 12,104 real-world files measured when it was set (85 units).
  Going deeper reports one `E_PARSE` at the token that would open unit 257, with fix-it "bind inner sub-expressions to `let` locals, move inner parts into helper functions, or name deep types, so that nothing nests this deep" and no edit.
  Parsing of that file stops there.
  The file publishes no import, `pub use` or declaration, and it reports no later diagnostic of its own.
  The other files of its package are checked and report as usual (`docs/diagnostics.md`, "E_PARSE: nesting budget").

### 3.4 Second-Class `mut` Parameters, `#into` Call-Site Conversions & `#verify`

**Opt-in single-hop `#into` conversions (`into` parameters & `?`).**
- **Contextual `into` parameter modifier**: `into p : T`, `into w~ : T = def`, and `into opt? : T` opt that parameter into single-hop call-site conversion.
  `into` is a contextual keyword only in parameter position (`let into = 42` and `fn f(into : Int)` remain valid). Combining `into` with `mut` (`into mut` / `mut into`) or using `into` on `extern "C" fn` or closure parameters is `E_PARSE`. Callees keep concrete non-generic ABIs (zero monomorphization bloat);
  function pointer types `(Target) -> R` and `dyn Trait` are unaffected.
- **`#into` / `#[into]` converters**: placed on an inherent static function on the target type (`#into [pub] fn Target::from_xxx[T...](v : Src) -> Target`) or an inherent instance method on the source type (`#into [pub] fn Src::to_xxx[T...](self : Src) -> Target`). Violations report `E_INVALID_INTO`: must be defined on a local `struct`/`enum` (not a free `fn` or `impl` method), must take exactly 1 plain positional non-`mut` non-`World` parameter, and must either have `self : Src` (instance method) or return `Target` / `Target[...]` (static function). `#into` and `into` propagate across packages via `.pionsig v1` and `.pionstub`.
- **Strict 3-source lookup scope** (never scans unrelated imported packages):
  1. Target type `Target`'s defining package (`Target::*` static `#into` functions; cross-package requires `pub`);
  2. Source type `Src`'s defining package (`Src::*` instance `#into` methods; cross-package requires `pub`);
  3. Compiler built-in zero-overhead table: `String -> StrView` (`.as_view()`) and `Bytes -> BytesView` (`.as_view()`).
- **Trigger sites, strict 1-hop & two-tier deterministic priority**: triggers only when `Src != Target` (`Src == Target` passes through with zero conversion) at (1) direct function/method/Pion-JSX calls on parameters marked `into` (including `into opt? : Target` called as `opt=src`, which converts `src` to `Target` before wrapping in `Some(...)`), and (2) `expr?` (`ETry`) on `Result[A, E1]` inside a function returning `Result[B, E2]`. Never chains `A -> B -> C`. Matching candidates are partitioned into **Tier 1** (source parameter type is not a bare type parameter `T`, plus built-ins and `self` methods) and **Tier 2** (source parameter type is a bare type parameter `T`, e.g. `Live::of_value[T](v : T) -> Live[T]`). A unique Tier 1 match wins over Tier 2;
  if Tier 1 is empty, a unique Tier 2 match is chosen;
  `>= 2` matches in the winning tier report `E_AMBIGUOUS_INTO` listing all conflicting candidates;
  0 matches report `E_TYPE_MISMATCH`.
- **Generic `into` targets**: when an `into` parameter's type still mentions the callee's own unbound type parameters (`fn View::measured[K : Eq](self : View, into key : Live[K])`), the target must be a nominal `struct`/`enum` type (a bare `into x : K` never converts;
  `K` simply binds to the argument) and the argument's type must be fully known.
  Only parameters still unbound in the callee's declared parameter type are open;
  ones already bound at the call, including to the caller's own type parameters, are fixed.
  An argument that already instantiates the whole parameter type (`Live[Int]`;
  for `into k? : Pair[K, K]`, never `Pair[String, Int]`) passes through unconverted.
  Otherwise each single-hop candidate is instantiated from the source type alone (`ReadSignal[String]` gives `Live::of_signal` the result `Live[String]`) and its concrete result must instantiate the target, binding `K` (here `K = String`);
  candidates whose bindings violate the callee's bounds on those parameters (`K : Eq`) are excluded.
  Tier selection and `E_AMBIGUOUS_INTO` apply unchanged across the remaining candidates, and the recorded conversion (and the parameter's binding) always uses the concrete result type.
  Applies to positional, labeled and `into opt? : Live[K]` parameters of functions and methods alike.
- **Leading-dot variants through one hop**: a leading-dot argument `.V` / `.V(args)` passed to an `into` parameter of type `Target` first means `Target`'s own variant whenever `Target` has `V` (`v.align(.Is(.Center))` is unchanged). Only when it has none, the distinct source types of `Target`'s static `#into` converters (`Target::*`, instantiated from `Target`) that have a variant `V` (an enum's, or `Some`/`None`, `Ok`/`Err`) are collected;
  exactly one gives the argument's expected type, after which the ordinary single-hop conversion applies (`into a : Live[Align]` accepts `.Center` and `into l : Live[Len]` accepts `.Px(12.0)` via `Live::of_value`). None or several leave the argument checked against `Target` itself (the usual `E_TYPE_MISMATCH`);
  no second hop is tried (`into l : Live[Option[Align]]` accepts `.Some(.Center)` and `.None`, never a bare `.Center`).
- **Pion-JSX synergy**: `prop=>{ expr }` remains lexically explicit (`prop=fn() { expr }`);
  when passed to an `into` parameter (e.g. `into text~ : Live[String] = .Is("")`), unannotated closures infer their return type (using a unique `#into` `TFn` target hint when available) and match `#into` converters such as `Live::of_fn`.

**`mut` parameters (all code).** A parameter written `mut p : T` (top-level `fn`s, methods, trait methods and `impl` methods; `mut self` included) is an in-out parameter:
- It must be a plain positional parameter: `mut p~`, `mut p?`, `mut p : T = d`, `mut` on `extern "C" fn` parameters and on closure parameters are `E_PARSE`.
- Inside the body `p` is a mutable binding: `p = v`, `p.f = v`, `p[i] = v`, and passing `mut p` down are allowed.
  A closure may not capture a `mut` parameter (`E_TYPE_MISMATCH`;
  `E_VERIFY_CLOSURE_CAPTURE` in `#verify` code).
- Call sites pass `mut <place>` where a place is `x`, `x.f1.f2`, `a[i]` or a combination, rooted at a `let mut` binding or a `mut` parameter;
  a field written through it must be a `mut` field;
  an index must be a simple expression (locals, literals, fields, arithmetic;
  no calls). A method whose receiver is `mut self` is called as `recv.m(...)` without `mut`, and `recv` must be such a place.
  Violations are `E_TYPE_MISMATCH`: an immutable root (with the `let` → `let mut` edit), a plain argument for a `mut` parameter (with a `mut ` insertion edit for identifiers), `mut` for a non-`mut` parameter, a non-place, an argument type that is not exactly the parameter type.
  `mut <place>` anywhere else (an expression, a builtin's argument) is `E_TYPE_MISMATCH` (or `E_PARSE` outside an argument list).
- Aliasing (`E_VERIFY_ALIASING`, all code): within one call (receiver included), the place of a `mut` argument must not equal, contain or be contained in the place of any other argument (`f(mut a, mut a)`, `f(mut s, mut s.x)`, `f(mut s.x, s)`, `f(mut a[i], mut a[j])` are rejected;
  distinct fields `f(mut s.x, mut s.y)` are fine), and must not be rooted at a local read by another `mut` argument's index (`f(mut a[k], mut k)`).
- A function with `mut` parameters cannot be used as a first-class value (`E_TYPE_MISMATCH`);
  a trait with `mut` parameters is not object-safe for `dyn` (call it through a generic bound);
  an `impl` method's `mut` markers must match its trait's (`E_TRAIT_METHOD_SIGNATURE`).
- Evaluation: arguments (named ones included, also for trait-method calls) are evaluated left to right as written, then omitted default / optional arguments in parameter order;
  each default parameter expression is evaluated in the callee's package and generic context with only prior parameters (`0 .. p - 1`) in scope (never capturing caller locals);
  a `mut` argument's place is read at its position (the container and index of `a[i]`, or the object owning the field of `o.f`, are evaluated once, there, and the write-back targets that same element or field), and after the call returns every `mut` place is assigned the final value in argument order.

**ABI.** A `mut` parameter is passed as `l`: a pointer to a 64-bit value slot (uniform heap-slot encoding: `Int`/`UInt` as sign/zero-extended `l`, `Double` as `d` bits, objects as `PionObj*`) whose value is owned by the caller side.
The caller moves the place's current value into a fresh `alloc8 8` slot, passes its address, and after the call assigns the slot's value back to the place (ordinary assignment semantics, so cells, fields and bounds-checked elements behave as `place = v`).
A whole `let mut` or `mut`-parameter variable whose stack slot already has that layout (an 8-byte `l` value of exactly the parameter type, not captured by a closure, not borrowed by a live alias) is passed as the address of its own slot instead, with no copy and no write-back.
An `l`-typed `mut` parameter of a native (non-C-ABI) function is used in place: reads load the slot, `p = v` stores `v` into it and releases the previous value, and `mut p` forwards the same address, so entry and exit cost no RC operation (one the body never reassigns is loaded once).
Other `mut` parameters (`w` / `s` / `d` slots, C-ABI exports) are copied into an ordinary owned local (retained) and, on every exit path, stored back into the slot, releasing the slot's previous value.
A plain argument of a call with `mut` arguments is retained for the call unless it is a literal, a constant, or an immutable field / tuple projection of a variable the call cannot release (a non-`mut` parameter, an owned local or a `mut` slot that is not one of the call's `mut` places).
A binding of an enclosing `match` / `is` whose scrutinee was retained for the match counts as such a variable: the retained scrutinee outlives every arm.
A block-scoped borrowed `let` (a `mut` field or `mut` local read, or an array element) whose borrow region `borrow_cert` certified through the call is not retained either when every `mut` argument is a plain local variable other than it (`mut r`, no closure cell): reassigning such a slot releases only the slot's own reference.
A `mut` RC field read in an argument of a direct call whose `mut` arguments, if any, are all plain local variables (`mut r`, no closure cell, not mentioned by that argument) is retained for the call only when the callee's release summary (`borrow_oi_rel`, or the `@pir-v1` facts of another package) may write that field (`F:`), releases an array or map slot (`A:` / `M:`), or is unknown (`!T`, trait-bounded and `ext:` callees).
A builtin call emitted through `bo_emit_builtin_pinned_args` (every builtin, not an `extern "C"` function) with no `mut` argument retains such a read only when the builtin's own release effects (`borrow_oi_builtin_eff`) or those of evaluating that argument and every later one may write that field, release an array or map slot or are unknown.
So `buf.blit_to(self.aad, 0, 0, n)` (`Bytes::blit_to` releases nothing) keeps no retain, while `self.ks.contains(k)` over elements with a custom `Eq` (a user callback, `!T`), slot stores and removals, `clear`, `take*` and concurrency primitives keep it.
Indirect calls and `extern "C"` functions retain every such read.
A `let mut` local that no closure captures is never snapshotted before a later argument that may write heap memory: only an assignment or a `mut` argument can change it, and those are ordered by the rule above.
`match` / `is` over a `let mut` local (no closure cell, not a `mut` parameter) binds its payload without a retain when no arm assigns it, passes it as `mut`, hands it to a `take*` builtin or receives the match's value in it, and the local cannot be moved out while the arm runs.
`match` / `is` over a `mut` RC field of a struct reached through an immutable chain (a non-`mut` parameter or immutable local and immutable fields, as `self.f`) binds its payload without retaining the field when no arm's release effects (`borrow_oi`) may write that field, release an array or map slot or are unknown, and no arm rebinds the chain's root.
Those bindings borrow from that root, which cannot be moved out while the arm runs.
Functions with `mut` parameters are never inlined.
The emitted IL is plain QBE (the Wasm32 backend treats the passed slot as escaping);
this ABI is part of `PION_COMPILER_ABI_REV` `pionc-v0.17`.

**`#verify`.** A `#verify` function / method (or every method of a `#verify impl`, or every function of a `[verify] enabled = true` package, §6;
`#verify_opaque` opts out) is additionally checked by these rules;
non-`#verify` code is unaffected.
Types are classified as **Forbidden** (`World`, `Ptr`, `Scope`, `Channel`, `Mutex`, `AtomicInt`, `Strong`, `Weak`, `Float`, `dyn Trait`, `ImmArray[U]` where `U` is Forbidden or Unique, or anything containing them), **Unique** (`Array`, `FixedArray`, `Bytes`, `StringBuilder`, `Map`, structs with a `mut` field, generic parameters, and anything containing a Unique type) or **Copy** (everything else: integers, `Double` as an opaque 64-bit bit pattern, `Bool`, `Byte`, `Char`, `Unit`, `String`, `ImmArray[C]` of a Copy type `C`, immutable structs / enums / tuples / `Option` / `Result` of Copy types).
- `E_VERIFY_UNSUPPORTED`: a Forbidden type in a parameter, the return type, a binding or an expression (reported once per type per function);
  `physical_equal(...)`;
  `black_box(...)` (a benchmarking barrier only;
  `bench_loop` is likewise rejected by Lean extraction);
  built-in `simd_*` bulk functions (`simd_fill_rgba8`, `simd_fill_rgba8_bytes`, etc.;
  move into `#verify_opaque` helpers);
  custom built-in `impl Eq` equality (`==`/`!=`, `.contains`, `#derive(Eq)` containers, generic forwarding, or `[T : Eq]` bounds reaching a custom `impl Eq` type, including cross-package;
  payload-less enums with custom `impl Eq` do not emit default `BEq` instances in Lean 4);
  floating-point `Double` literals / arithmetic / comparison operators (`==`/`!=`/`<`/`<=`/`>`/`>=`), `Map` keys containing `Double` or `Float` (including through generic instantiation), or non-bit-pattern methods on `Double` (only `Double::from_bits`, `.to_bits()`, `.reinterpret_as_uint64()`, `.reinterpret_as_int64()`, `.is_nan()`, `.is_inf()`, `.is_finite()`, `.compare(other)` with total-order semantics `NaN == NaN > +Inf > ... > +0.0 == -0.0 > ... > -Inf`, and `UInt64::reinterpret_as_double()` are allowed on `Double` in `#verify`);
  or shallow-copying / aliasing builtins on `Unique` elements (`Array::make`, `FixedArray::make`, `FixedArray::fill`, `FixedArray::blit_to`, `Array::copy`, `Array::extend`, `FixedArray::copy` require a `Copy` element type;
  `Map::copy` requires `Copy` key and value types;
  `Map::get` requires a `Copy` value type).
- `E_VERIFY_MOVE`: a Unique local is moved by `let y = x`, `y = x`, storage into a struct / enum / array / tuple literal or a storing builtin (`push`, `set`, `fill`, variant constructors), `Option::unwrap_or` / `Result::unwrap_or` on a `Unique` payload, `return` / tail position;
  moving a path `x.f` / `x[i]` moves `x` (and moving out of a compound `Unique` `EField` / `EIndex` or non-place `match` / `is` scrutinee consumes its operand). Reading a moved binding is an error;
  moves merge across `if` / `match` branches (moved on any non-diverging branch ⇒ moved after, and `match` arm guards carry their moves into later arms on fallthrough), short-circuit `&&` / `||` preserve pre-RHS moves, loop bodies propagate `continue` into C-style `for` step expressions and the next iteration and preserve both 0-iteration entry moves and `break` moves after the loop, and `x = new` revives `x`. `x.copy()` produces an owned copy for `Copy`-element containers.
- `E_VERIFY_BORROW_ESCAPE`: a non-`mut` Unique parameter is a read-only borrow (calls with non-`mut` parameters never consume the argument): it may be read, indexed, passed on read-only and `.copy()`ed (for `Copy`-element containers), but not written (field / element assignment, mutating builtins such as `push` / `pop` / `set` / `swap` / `clear` / `sort` / `fill` / `blit_to` / `extend`) nor moved (bound by `let`, stored, returned, consumed by `unwrap_or` or a non-place `match` / `is` scrutinee). Mutating through a non-place receiver expression (such as `mk().push(1)` or `({ a }).push(1)`) is also rejected with `E_VERIFY_BORROW_ESCAPE`. Pattern and `for x in` bindings projected from a borrowed (or any place) Unique value are read-only too.
- `E_VERIFY_MUT_ESCAPE`: a `mut` parameter (or a Unique binding projected from it) cannot be moved out (bound by `let`, stored, returned); use `.copy()`.
- `E_VERIFY_CLOSURE_CAPTURE`: a closure may capture only immutable Copy bindings.
- `E_VERIFY_ALIASING` (borrowed views): while `for x in r` iterates (any element type) or a `match` arm / `is` branch / `guard ... is` binding holds a Unique part of a place rooted at `r`, `r` is pinned: writing through it (field / element assignment, mutating builtins, `mut self` calls), rebinding it, passing it as `mut <place>` or moving it is an error until the loop body / arm / branch / enclosing block ends.
- `E_VERIFY_UNVERIFIED_CALLEE`: `#verify` code may call `#verify` / `#verify_opaque` functions and methods, `extern "C"` functions, builtins, closures and trait-bound methods;
  calling an unmarked user function is an error (the marks travel in `.pionsig` / `.pionstub`). Instantiating a generic callee's bound `T : Trait` with a concrete type from `#verify` code requires every method of that `impl` to be `#verify` / `#verify_opaque`.
- Runtime arithmetic (only in `#verify` functions, so ordinary code keeps its codegen): integer `/` and `%` panic with `division by zero` when the divisor is 0 (including `Byte` and `Int8`), and signed `Int` / `Int64` / `Int8` `MIN / -1` and `MIN % -1` panic with `integer overflow in division`;
  `<<` / `>>` panic with `shift amount out of range` unless `0 <= rhs < 8` (`Byte`, `Int8`) / `32` (`Int`, `UInt`) / `64` (`Int64`, `UInt64`), comparing the count at its own width (a 64-bit count is never truncated, so `1L << (1L << 32)` panics). Other integer arithmetic wraps (two's complement for signed, 8-bit unsigned wrapping for `Byte` arithmetic, negation, and compound assignments) in all code.

**ResolvedInfo side tables** (on `TypeChecker`, recorded for expressions and calls inside `#verify` functions, for the Lean extractor): `expr_tys` (`span_key(expr span)` / pattern-binding span → type), `call_targets` (call span → `pkg::fn`, `pkg::Type::method`, `Trait::Type::method`, `builtin::...`, `closure::name`), `call_type_args` (generic instantiation), `call_arg_order` (resolved parameter slot → written argument index, `-1` for defaults / implicit `None`), next to `let_infer`, `closure_infer`, `dot_variant_resolve`;
`mut_recv_calls` marks `mut self` calls for codegen.


### 3.5 Lean 4 Extraction (`pionc extract-lean`, Pion-LLBC)

`pionc extract-lean` (§5.5) translates the `#verify` closure of a checked workspace into Lean 4 on top of `Aeneas.Std` and the thin `PionLean` library (`lean/`, Lean `v4.36.0-rc2`, Aeneas `1dc8ad31b1`). Ordinary compilation never runs it and gains no syntax for it.

- **Closure.** Every `#verify` function, method and `impl` method (non-`#verify_opaque`) of the extracted packages, plus everything they reach: called `#verify` functions (any package), `#verify impl` dictionaries passed for trait bounds, the structs / enums / traits / constants they mention, and called `#verify_opaque` / `extern "C"` functions (as axioms only).
- **Pion-LLBC** (`compiler/src/core/llbc.pion`): a structured IR built from the AST and the ResolvedInfo side tables.
  Pure expression trees (literals, variables, wrapping arithmetic, comparisons, field / tuple reads, constructors) and monadic steps (calls, `/ % << >>`, indexing, `?`, `mut` arguments) are separated in strict left-to-right order (a pure operand is copied when a later operand may write it);
  `for` (C-style, `..` / `..<` / `..=` without computing `end + 1`, `for [i,] x in arr`), `while`, `guard`, `?`, compound assignment, named / default / optional arguments (`call_arg_order`), leading-dot variants, `..base`, tuple destructuring, `is` / `&&` conditions, literal patterns and match guards (falling through to later arms) are desugared into `if` / `match` / `loop` / `break` / `continue` / `return`. Every binding gets a function-unique name and a type;
  struct / enum / trait names are globally qualified.
- **Lean output per package `pkg`** (module root `Pkg`, `my_pkg` → `MyPkg`;
  namespace `pkg`): `Pkg/Types.lean` (structs → `structure`, recursive structs / enums → `inductive` (mutually recursive SCCs in `mutual … end`;
  a recursive struct gets `Name.f` accessors and `Name.set_f` updates), traits → `structure Trait (Self : Type _)` of methods, `#derive(Eq)` and payload-less enums → `deriving BEq` + `Pion.Eq` instance), `Pkg/Funs.lean` (constants, functions, `impl` dictionaries `Type.Insts.Trait`, in dependency order;
  (mutually) recursive functions are `partial_fixpoint` in `mutual … end`), `Pkg/FunsExternal_Template.lean` (axioms of the external callees, rewritten on every run;
  definitions that transitively call one are `noncomputable`, everything else stays executable with `#eval`) and `Pkg/FunsExternal.lean` (a copy of the template, written only when absent or still identical to the previously generated template, so a package builds out of the box and a user-edited file is never overwritten). Upstream packages are imported as `Dep.Types` / `Dep.Funs`. Lean keywords are `«»`-escaped;
  user items named like names the generated code uses (`ok`, `loop`, `Result`, `Option`, …) get a trailing `_`. All emitted prelude references (`_root_.Aeneas.Std.*`, `_root_.Pion.*`, `_root_.Option.*`, `_root_.Bool.*`, `_root_.BEq`, `_root_.inferInstance`, …) and resolved global user items (`_root_.<pkg>.<name>`) are root-qualified so enclosing type namespaces, fields, constructors, or inherent methods cannot shadow them;
  references to types or functions inside a currently-elaborating recursive `mutual` group use package-qualified `<pkg>.<name>` without `_root_.`.
- **Types.** `Int` `Std.I32`, `Int64` `Std.I64`, `UInt` `Std.U32`, `UInt64` `Std.U64`, `Byte` `Std.U8`, `Int8` `Std.I8`, `Double` `Pion.Double` (64-bit bit-pattern wrapper), `Bool`, `Char`, `String`, `Unit`, `Option[T]` `Option T`, `Result[T, E]` `Pion.Res T E`, `Array[T]` `Pion.Array T`, `FixedArray[T]` `Pion.FixedArray T`, `ImmArray[T]` `Pion.ImmArray T`, `Bytes` `Pion.Bytes`, `ImmBytes` `Pion.ImmBytes`, `StringBuilder` `Pion.StringBuilder`, `Map[K, V]` `Pion.Map K V`, tuples `A × B × C`;
  type parameters stay polymorphic (`{T : Type _}`), each bound `T : Tr` is an explicit dictionary parameter `(inst_T_Tr : Tr T)`, and a type parameter compared with `==` or used as a `Map` key gets `[Pion.Eq T]`.
- **Functions.** `def f (a : A) … : Result R`;
  with `mut` parameters the result is `R × B × C` (`B × C` when `R = Unit`, a single `B` for one) and every exit returns the final values of the `mut` parameters.
  Mutable state is threaded functionally with fresh SSA names: `x = e` → `let x1 := e`, `s.f.g = e` → nested `{ s with f := { s.f with g := e } }`, `a[i] = e` → `Pion.Array.set`, and a `mut <place>` argument is read before the call and written back field by field afterwards (`mut s.x, mut s.y` update the same `s` in order). Integer `+ - * & | ^` and unary `-` are the wrapping `Pion.I32.add/sub/mul/band/bor/bxor/neg` (per scalar type);
  `/ % << >>` are `Pion.I32.div/rem/shl/shr`, failing exactly like the native `#verify` checks (`divisionByZero`;
  `integerOverflow` for `MIN / -1`, `MIN % -1` and a shift amount outside `[0, bits)`);
  a shift of a non-`Int` left operand by an `Int` count is the mixed `Pion.I64/U32/U64.shl_i32/shr_i32`;
  `lnot` and `rotate_left(n : Int)` / `rotate_right(n : Int)` on `Int`/`Int64`/`UInt`/`UInt64` are total pure helpers (`Pion.I32/I64/U32/U64.{lnot,rotate_left,rotate_right}`, rotating by `n` modulo bit-width via Lean's `BitVec.rotateLeft`/`BitVec.rotateRight`, matching QBE `ror` and Wasm32 `i32.rotr`/`i64.rotr` without trap checks);
  `UInt64::mul_hi(other : UInt64) -> UInt64` is the total pure helper `Pion.U64.mul_hi` (`BitVec.ofNat 64 ((a.bv.toNat * b.bv.toNat) / (2 ^ 64))`, matching QBE `umulh` and Wasm32 32×32 lowering);
  comparisons are `Bool` (`Prop` in `if` conditions);
  `debug_assert(c, …)` is `Pion.debugAssert c`, unreachable code `Pion.panic`.
- **Control flow.** Each loop becomes `f_loopN.body` (`Result (ControlFlow σ σ)` over the loop-carried variables σ, or `ControlFlow σ (Sum R σ)` when it may `return`) and `f_loopN := loop (fun σ => f_loopN.body …) σ` (`Aeneas.Std.loop`);
  other free variables are parameters.
  An `if` / `match` whose other branches diverge, or that contains `break` / `continue`, takes the rest of the block into its branches;
  one that updates outer variables returns them as a tuple (`Sum R σ` with an early `return`) that the rest of the block destructures;
  one in tail position ends the function itself.
  The generated `do` blocks use only the subset of Aeneas' `do` elaborator (no early `return`, every `if` has an `else`).
- **Not extractable** (`E_EXTRACT_UNSUPPORTED`, nothing is written): closures and closure calls, string interpolation, `as`, builtins without a `PionLean` model (e.g. `Array::sort`, `String` methods other than `length`, integer bitop methods `leading_zeros`/`trailing_zeros`/`count_ones`), `Byte` and `Int8` shifts, trait dictionaries inside a recursion cycle.
  (A loop of a recursive function is emitted as a directly recursive `partial_fixpoint` definition in the function's `mutual` block instead of through `Aeneas.Std.loop`.) `String` and `StringBuilder::to_string` assume valid UTF-8 byte sequences in `#verify` (matching Lean's `String`);
  a string literal or pattern whose bytes are not valid UTF-8 (raw `\x80`..`\xFF` escapes) is not extractable.

### 3.6 Verified QBE Translation Validation (`tools/qbe_tv`, `tools/qbe_tv_cli`)

`tools/qbe_tv` (`[verify] enabled = true`, extracted to Lean as `QbeTv`) checks that a QBE function after the SSA optimisations refines the function before them;
`tools/qbe_tv_cli` (`qbe-tv`) is the untrusted text front end.

- **Subset.** `ir.pion`: integer `w` / `l` values (a `w` value is kept zero-extended), `par`, unary / binary operators with `vendor/qbe/fold.c` semantics (`div` / `udiv` / `rem` / `urem` trap on 0 and on `MIN / -1`), selects (`Inst.Sel`: `sel0 c` and each `sel1 t, e` after it, `t` when the `w` value `c` is not 0, else `e`), loads / stores of 1 / 2 / 4 / 8 bytes, calls, `alloc`, phis, `jmp` / `jnz` / `ret` / `hlt`.
  The front end accepts `umulh` only as `=l umulh`, which returns the high 64 bits of the unsigned 128-bit product of two 64-bit operands.
  `bswap` (`w` / `l`, the low 4 / 8 bytes reversed) is the validator operator `UnOp.Bswap`: it reads its operand at its own class, folds constants, and is otherwise an opaque node, so a `w` truncation never moves inside an `l` swap and a swap is not matched against its shift / mask definition.
  The validator folds constants and orders operands by commutativity without reassociating `umulh`.
  An instruction's value also goes through `vg_canon_bin_inst`: `and x, 0xff` / `0xffff` (`l`: `0xffff_ffff`) is the zero extension of the low bits (`bitopt`), and `or` / `xor` / `add` of `shr x, s` and `shl x, W - s` (`0 < s < W`, same class, same `x`) is `ror x, s` (`fuse_rotate`);
  a select is `e + (t - e) * (c != 0)` (`vg_canon_sel`, after folding equal arms and a constant `c`), so the value graph needs no select node, and a source phi whose two arms leave the same `jnz` (directly or through a block whose only predecessor is the branch) is that select (`phi_select`).
  The front end skips functions that use anything outside this subset.
- **Refinement.** Every terminating execution of the source with a result (return value or `hlt`, plus the final world after its loads / stores / calls / allocs) is matched by an execution of the target with the same result.
  Loads and trapping divisions of the source may be dropped (they do not change the world unless they trap, and a trap is undefined behaviour);
  every other effect is kept in order with equal operands.
- **Solver vs. checker.** `build_cert` (untrusted) computes a `Cert`: a frozen value graph (`canon.pion`, an append-only hash-consed DAG whose rewrites are exact 32 / 64-bit identities), the symbolic value of every source / target temp, the initialisation certificates (`savail` / `tavail`), the branch facts, the target-to-source block map, and the matched block pairs, each with the facts it claims at its entry (`entry`: facts of the source edge into it, of the target's branch, or about a phi of its head whose argument on the edge is a known constant), its replay steps (`MatchEff`, `SkipSrcReadOnly`, `SrcJmp`, `SrcJoin`, `TgtJmp`, `BothJmp`) and its end (`EndRet`, `EndHlt`, `EndJmp`, `EndJnz`, `EndSrcBranch`, `EndTgtBranch`, naming the successor pairs).
  The replay carries the facts known so far along the source's chain of blocks (`chain_enter`: those that do not depend on the block entered, plus the facts of the edge and of that block), and `next_ok` checks every claimed entry fact on every edge into a pair.
  `verify_cert` re-checks all of it from the two functions alone;
  `validate_fn(src, tgt) = build_cert` then `verify_cert`.
- **Cost.** No pass is super-linear in the value graph per query: `vg_intern` probes an open-addressing index (`ValGraph.buckets`, rebuilt below load ½;
  only an accelerator, every hit is compared with `sym_node_eq`), `blk_mentions_table` decides "depends on block b" for every node in one forward sweep (used by `check_avail` once per mapped source block and by `check_facts` once per run of facts of a block), `facts_of` / `fact_in_blk` / `bm_has` binary-search the solver's block-sorted `facts` / `bm_t` (on unsorted input they only find fewer entries), `compute_avail` is one reverse-postorder pass over the dominator tree (Cooper–Harvey–Kennedy), and `compute_facts` keeps at most 16 facts per block (the most recent edge facts first) and prunes until every fact holds on every incoming edge.
- **`qbe-tv --trace <dump>`** validates, for every function of a `qbe -d MGK` dump, `After load elimination` directly against `After GCM` (GVN, `simplcfg` and GCM in one step;
  `Slot coalescing` instead, counted as skipped, when coalescing killed or fused slots), then `After GCM` against `After rotate fusion` (`threadjmp`, `ifconvert`, `bitopt`, `fuse_rotate` in one step;
  `-d K` prints that snapshot, the last before the ABI lowering, and nothing else changes in a build without `-d`);
  refinement composes, so the two steps validate `After load elimination` → `After rotate fusion`. A function whose counted loops were expanded between two `After GCM` snapshots counts as skipped (that step is not validated). **`qbe-tv --pair <before.ssa> <after.ssa>`** validates the functions of two files by name.
  Both print `VALIDATED` / `SKIPPED` / `REJECTED <fn>: <reason>` and `validated=N skipped=M rejected=K`;
  exit 1 when something is rejected, 2 under `--strict` when something is skipped.
- **Gate.** `scripts/test-tv.sh <pionc> <qbe>` (part of `verify-all.sh` [5/6] and `test-linux.sh` [6/6]): the real `qbe -d MGK` traces of `tests/tv/opt_suite.pion` and `tests/lean/{codec,algos,captable}` all validate (opt_suite with 0 skipped),
  the trace of `tests/e2e/p85_ror_bitops/rotfuse.ssa` validates in full (rotate idioms, fused into `ror` inside the validated window),
  the same traces with a `jnz` swapped after GCM or after rotate fusion are rejected, `tests/tv/good` validate, every `tests/tv/adversarial` miscompilation is rejected,
  and `tests/tv/qbe_bugs` (reproducers of the `vendor/qbe` bugs B1–B6 that `qbe-tv` + differential fuzzing found: `gvn.c` `dedupjmp` low-32-bit `jnz`,
  `copy.c` `phicopyref` phi class and `dwl` shift by 32, amd64 `jnz`/`sel` reusing a 64-bit ZF or a shift's ZF, amd64 text-asm shift immediates;
  and B7–B13 from the Lean-model review: `copy.c` `dwl` keeping a phi's narrowness mark after the assumption it rests on was refuted (now rolled back to the enclosing `and` arm),
  `gvn.c` `usecls` treating every jump use as 32-bit (a `retl` of the `jnz`-tested temp is 64-bit), `load.c` forwarding a narrow store to a load at a higher offset without masking the bits shifted down from above it,
  `mem.c` promoting an l-class `loadsw`/`loaduw` of a 4-byte slot to a copy instead of an extension (and not promoting one of an `s` store),
  `copy.c` `copyref` replacing `=l cnew %w, 0` by the narrower `w` temp, and B13 `phicopyref` replacing an `l` 0/1 phi by the `w` `jnz` argument) give exact results through text assembly and `--obj`,
  and their trace validates (except B10/B11c/B11d, whose slot rewrites precede the first traced snapshot or use class `s`). `tests/e2e/p100_qbe_soundness` adds the pure-Pion B7 reproducer (dev,
  `--release`, Wasm32). `scripts/test-lean.sh` extracts `tools/qbe_tv`, builds `QbeTv` and checks the proofs about it: `tests/lean/proofs/QbeTvSem.lean` (exact 32 / 64-bit operator semantics,
  QBE function semantics, the value-graph denotation, `vg_intern` / `check_vg_dag` / `vid_mentions_blk`), `QbeTvCanon.lean` (soundness of `fits_bits` and of every `canon.pion` rewrite,
  over any graph `check_vg_dag` accepts), `QbeTvInst.lean` (`vg_canon_bin_inst` and `vg_canon_sel`) and `QbeTvProofs.lean`.
- **Proof (end to end).** `validate_fn_sound` (and `verify_cert_sound` for any `Cert`) is proved with zero `sorry` / `admit` / `bv_decide` / `native_decide`, and `#print axioms` of it and of every other theorem in `tests/lean/proofs/CheckAxioms.lean` shows only `propext`, `Classical.choice` and `Quot.sound`:
  `validate_fn src tgt = ok true → evalFunc src oracle args w0 fuel = some res → ∃ fuel', evalFunc tgt oracle args w0 fuel' = some res`, for every world type, world oracle, argument list, initial world and fuel.
  The layers: `QbeTvFacts.lean` (`wf_code`: blocks, an entry block without phis, successors in range and every instruction destination in `[0, ntemps)` (code 16 otherwise);
  `build_info`, `check_facts`, `check_avail`), `QbeTvReplay.lean` (`check_src_defs` / `check_tgt_defs`, the phi definitions: fold, sole predecessor, select, equal arguments), `QbeTvChain.lean` (the facts carried along a pair: `chain_enter`, `edge_cf_set`, `entry_ok`), `QbeTvSim.lean` (the source run against a look-ahead symbolic environment fixed on each block entry), `QbeTvChecks.lean` (views, `match_effect_c`, the skips, `head_ok` / `edge_ok` / `next_ok`, `check_end`, trivial blocks), `QbeTvTgt.lean` (the target invariant and its stability while the source moves inside a pair) and `QbeTvProofs.lean` (one replay step and the replay loop, induction on the source fuel over the pairs, the decomposition of `cert_fail_code = 0`).

### 3.7 QBE Backend Contract Check (K1) and the Lean Inputs Lock

- **Switch.** `qbe -K` or `PION_QBE_CHECK=1` (any other value, or none, leaves it off, the default for every user build).
  The check reads the function and never changes it: the SSA `pionc` writes and the object or assembly bytes `qbe` writes are the same with it on or off, and neither the switch nor the environment variable is part of any CAS key.
  `PION_QBE_CHECK_STATS=<file>` makes a checking `qbe` append `qbe-check target=<t> fns=<n> ins=<n> violations=<n>` to the file when it exits.
- **(a) Instruction contract.** In `vendor/qbe/check.c`, run after register allocation and block layout (`main.c`, after `layout_cold_blocks`), before `T.emitfn` or the object writers.
  Every instruction must be an operation that survives to the current target's emitters (`par*`, `arg*`, `alloc*`, `vastart`, `vaarg`, `blit0/1`, `sel0/1` and operations of other target families are rejected) with a class valid for that operation on the current target (for example, `div` on amd64 accepts only floating-point classes `s`/`d`, and `stoui`/`dtoui`/`uwtof`/`ultof` are lowered before the amd64 emitter).
  Each operand must be of a kind the operation takes (register, stack slot, constant, address, call descriptor, small integer; `call` accepts only a physical register or constant target);
  no virtual temporary, phi or register outside the target's register file is left.
  Every register is in the bank its class asks for (the result in the operation's class, operands in the classes of `ops.h`).
  On amd64 `storel` and `storew` may store an SSE register (stack arguments are stored with them whatever their class, encoded as `movq`/`movd`).
  `swap` exchanges two non-reserved registers of one bank (#536) and may not write any globally live register (`T.rglob`).
  Value operations take no memory operand on arm64 and at most two on amd64 (the first is moved into the result register).
  No instruction writes a globally live register (`T.rglob`), except the stack pointer moved by `add`, `sub`, `copy` or `salloc`.
  A return carries nothing or its call descriptor (as does a `jmp` a return was merged into), a table jump or `jnz` a register or a spill slot, every other jump nothing.
  The first violation prints the function, block and instruction and exits with status 1.
- **(a) ABI tables, at start-up.** `amd64_check_abi` (`amd64/targ.c`) and `arm64_check_abi` (`arm64/targ.c`) write the System V AMD64, Microsoft x64 and AAPCS64 register conventions down independently of the tables QBE allocates with.
  `T.rsave` (caller-saved) must hold only caller-saved registers, of the right bank, as many as `T.nrsave`;
  every allocatable caller-saved register must be in it;
  every allocatable callee-saved register must be in a list the prologue saves (`amd64_sysv_rclob`, `amd64_winabi_rclob` + `amd64_winabi_xclob`, `arm64_rclob`), which hold nothing else;
  a callee-saved register an emitter uses as scratch (Win64 `xmm15`) must be saved too, and the stack and frame pointers (and arm64 `x18`) are reserved.
  Listing Win64 `xmm6` as caller-saved (#48) fails here.
- **(b) Final frames.** `tests/qbe_contract/check_abi.py` compiles `abi_frame.ssa` (12 integers and 12 doubles live across a call, an 8 KB frame) for `amd64_sysv`, `arm64`, `amd64_win` and `arm64_win`, through the text emitter and through `--obj`.
  From the text: the prologue saves every callee-saved register the body uses at full width (`xN`/`dN` on arm64, never narrowed to `wN`/`sN`) and every saved slot (including FP/LR and `pushq` slots, tracked relative to entry SP) occupies a disjoint byte range, every epilogue restores exactly those from the same entry-SP ranges and returns with balanced SP (amd64 pops in reverse push order), and on Windows the fixture must allocate at least 8 KB and probe every page in order with verified loop labels and back-edges.
  Specifically, `arm64_win` touches every page including the final page before moving `sp`, while `amd64_win` probes every intermediate 4 KB page before `subq $fsz, %rsp` and touches the final page `(%rsp)` immediately after `subq` (within one guard page).
  From the object (`amd64/elf.c`, `arm64/macho.c` encode frames on their own): the function starts with the text prologue, encoded with exact probe branch displacements, and contains every text epilogue, encoded.
  Its `--self-test` feeds it mutants (a save, restore or probe dropped, a 32-bit narrowed arm64 fp save/restore, overlapping save slots including FP/LR and `pushq` collisions updated in both text and object, a restore from another cell, pops out of order, a probe bound short of the frame, a probe back-edge redirected to the done label in text or patched in the object, a changed object byte), all of which must fail.
- **Where it runs.** `tests/qbe_contract/run.sh <qbe>` (both parts, under a second, no `pionc`) runs in `test-linux.sh` after the QBE smoke test.
  CI sets `PION_QBE_CHECK=1` for the Linux x86_64 and arm64 bootstraps, the Linux E2E and the Windows x86_64 and arm64 bootstraps; macOS jobs do not run it.
  When `vendor/qbe/` changes (`scripts/ci-changes.py`, output `qbe_changed`), the Linux x86_64 bootstrap also runs `qbe -K -t arm64_apple` over the whole compiler's SSA (`PION_QBE_CROSS_CHECK=1`).
- **Lean inputs lock.** `scripts/lean-lock.sh <pionc>` runs `pionc extract-lean` for the packages of `tests/lean/extract-pkgs.txt` into a temporary directory and hashes, by relative path and content,
  every file it writes together with `lean/PionLean.lean`, `lean/PionLean/**`, `lean/lakefile.lean`, `lean/lean-toolchain`, `lean/lake-manifest.json`, `tests/lean/**/*.lean`,
  `tests/lean/extract-pkgs.txt`, `pion.toml` and `src/**` of the differential runners and negative extraction packages (`tests/lean/diff/native_runner`, `tests/lean/pr3_soundness/native_runner`,
  `tests/lean/pr3_soundness/neg_sb_write_char`, `tests/lean/pr3_soundness/neg_raw_byte`), the borrow certificate case generator `tests/lean/borrow_cert/gen_cases.py` with its templates `native_cases.pion.in` and `Eval.lean.in`,
  `tests/soundness/verify/**` (the base kernels and `Spec.lean` of the Lean tier of `tests/soundness/run_mutations.sh`, which `scripts/test-lean.sh` runs),
  and `scripts/test-lean.sh` (its `AENEAS_REV`).
  `test-linux.sh` fails when the fingerprint differs from `tests/lean/inputs.lock`; `--update` rewrites the lock with `status pending`.
  A new lock only records the inputs: it says nothing about whether they build or prove.
  `scripts/test-lean.sh` prints the fingerprint it built, and with `PION_LEAN_STAMP=1` marks a matching lock `status verified`.

---

## 4. Runtime ABI & Memory Layout (`runtime/pion_rt.h` & `runtime/pion_rt.c`)

Native embedders (and Pion callers via `std/os` `os::trim_memory(w)`) can call
`void pion_rt_trim(void)` at a phase boundary, outside drop callbacks.
It returns fully free native slab pages visible to the calling thread, empties its medium-block cache, and increments a global cross-thread trim epoch (`g_trim_epoch`).
Other live threads lazily flush their own TLS slab (`local_free`, `remote_head`, an all-free `bump` page) and medium-block (`med_free`) caches on their next allocator slow path, before they block in `pion_sleep_ms` or a channel receive wait, or explicitly at idle/wakeup points via `void pion_rt_trim_thread(void)` (`std/os` `os::trim_thread_memory(w)`).
`pion_rt_trim_thread` always flushes the calling thread: its free slab slots go back on their pages (an all-free `bump` page stops issuing, so the next trim can unmap it) and its medium-block cache is emptied;
call it where a thread goes idle after a burst of allocation, so the next trim returns the pages that burst emptied.
`void pion_rt_allocator_stats(int64_t *out, int32_t count)` (`std/os` `os::allocator_stats(w)`) snapshots up to 14 allocator counters (`slab_mapped_pages`, `slab_chunk_bytes`, `slab_shared_partial_pages`, `slab_shared_remote_lists`, `med_cached_bytes`, `tls_thread_count`, `trim_epoch`, `slab_advised_bytes`, `slab_live_bytes`, `slab_live_objects`, `med_live_bytes`, `large_live_bytes`, `large_cached_bytes`, `trim_pending_threads`) into `out[0..count-1]` with zero hot-path overhead (zero-filling `out[0..count-1]` on Wasm32 or non-slab runtimes);
it never writes past `out[count-1]`, so callers passing `count = 7` see the first seven unchanged.
With thread-owned slab pages (below) `slab_shared_partial_pages` (`out[2]`) is always `0` and `slab_shared_remote_lists` (`out[3]`) counts the batches of cross-thread frees not yet routed back to their pages.
`trim_pending_threads` (`out[13]`) is how many of the `tls_thread_count` threads have not flushed their caches since the last trim asked them to (an atomic flag per thread, read under the slab lock;
no other thread's free lists are read).
`slab_advised_bytes` (`out[7]`) is exact at the call: the bytes of the granules that `pion_rt_trim()` marked advised (and passed, by the time that trim returns, to `madvise` / `MEM_RESET`, whose result is not checked) and that no allocation has reused since (still counted in `slab_mapped_pages`).
`slab_live_objects` (`out[9]`) and `slab_live_bytes` (`out[8]`, the sum over size classes of objects times slot size) are the slab slots still allocated as counted by the last `pion_rt_trim()` of any thread (automatic trims included;
`trim_epoch` names it): the issued slots of each surviving page minus every free slot that trim staged or hid.
They do not move between trims (frees and allocations since are not seen), and free slots another thread still caches at the trim (its TLS free lists, until it flushes them on a slow path or via `pion_rt_trim_thread`) count as live.
So a trim taken after every other thread has flushed (a second trim after each ran `pion_rt_trim_thread`, or one with no other live thread) gives the live slab objects at that trim, and any other trim an upper bound of them.
Before the first trim they count every slot ever issued minus hidden ones (an upper bound that ignores frees).
Read from a snapshot taken right after a trim that followed every thread's flush, with no allocation since, `slab_mapped_pages * slab_chunk_bytes - slab_advised_bytes` far above `slab_live_bytes` means sparse pages pinned by few live objects (many threads, long-lived stragglers), not a growing live set.
At any other time `slab_live_bytes` still stands at the last trim while `slab_mapped_pages` follows allocations made since, so one such gap alone does not rule out growth.
One gap only hints at sparse pinning and does not rule out growth alongside it: tell real growth by the trend of `slab_live_bytes` over successive such post-trim snapshots.
`med_live_bytes` (`out[10]`) is exact at the call: the tier bytes (4 KiB to 256 KiB) of medium blocks handed out and not yet freed, in every thread;
a freed block a thread keeps in its medium-block cache counts in `med_cached_bytes` (`out[4]`) instead.
Native Linux and macOS runtimes with the slab allocator map every block over 256 KiB with `mmap` (a 16-byte size prefix, the length rounded up to 16 KiB, or to the OS page where that is larger) and keep up to 4 freed blocks of at most 16 MiB plus one such granule each for best-fit (at most 1.5x) reuse, which `pion_rt_trim()` unmaps.
`large_live_bytes` (`out[11]`) is exact at the call: the mapped bytes of such blocks handed out and not yet freed;
`large_cached_bytes` (`out[12]`) is the mapped bytes of the freed blocks kept for reuse, `0` right after `pion_rt_trim()` unless another thread freed a large block into the cache since that trim emptied it.
A block moving between the reuse cache and live use changes both fields under the lock the snapshot reads them under, so it never drops out of both;
the snapshot is not atomic across all fourteen fields (medium counters and blocks mapped or unmapped outside the cache move independently).
Both are `0` where blocks over 256 KiB come from the C allocator (Windows, and runtimes built with the `PION_RT_MALLOC` overrides).
`int32_t pion_rt_allocator_slab_classes(int64_t *out, int32_t max_classes)` (`std/os` `os::allocator_slab_class_stats(w)`) writes 5 `int64_t` per slab size class in ascending order (`class_bytes`, `mapped_pages`, `advised_bytes`, `live_objects`, `live_bytes`, counted as the totals above, under one lock) for at most `max_classes` classes and returns how many it wrote (18 at most).
`max_classes == 0` returns the class count (18) and writes nothing;
a negative `max_classes`, or a null `out` with `max_classes > 0`, returns `0` and writes nothing.
Each column sums to the matching `pion_rt_allocator_stats` slot (`out[0]`, `out[7]`, `out[9]`, `out[8]`) when nothing allocates or trims between the two calls.
Wasm32 and runtimes without the slab allocator return `0`.
Slab pages are thread-owned (as in mimalloc): each 64 KiB page belongs to the thread that mapped or adopted it, which issues its slots on demand and is the only thread that hands its free slots out again.
A slot freed on another thread (a frozen object) goes back, in batches, onto its own page, which then lists for its owner, so short-lived objects of one thread never fill holes left in another thread's pages of long-lived objects, and a page a burst of allocation emptied is unmapped by the next trim instead of staying pinned by objects of other threads.
A thread short of slots takes, in order, a batch from its own pages, its active page, its own pages with advised granules, then an orphan page, before mapping a new one (or running a due automatic trim).
An exiting thread puts its free slots back on its pages and leaves them as orphans that the next thread short of a page of that class adopts whole (the next trim unmaps those with no live slot);
no page ever refers to an exited thread.
`pion_rt_trim()` routes pending cross-thread frees and the caller's own free slots back to their pages, unmaps pages whose slots are all free, hands back the granules whose slots are all issued and free, and rebuilds every thread's page lists.
Trims run one at a time (an automatic trim is skipped while another trim runs), and a trim makes its system calls (`munmap` / `VirtualFree`, `madvise` / `MEM_RESET`, and the unmapping of the large-block reuse cache) only after it has released the slab lock that allocating threads take on their slow paths;
other threads are asked to flush their caches only at the end of that locked scan.
While a trim is still handing back granules of a page, the page stays off the lists of pages with advised granules and off the orphan lists (the only ways its held-back slots are taken again), so only its visible free slots can be handed out, by its owner;
once the trim has handed them back the page joins its owner's pages with advised granules, or the orphans if its owner exited meanwhile.
If the kernel refuses to unmap an all-free page (out of mapping entries), the trim only asks it to release the page's physical memory (`madvise` / `MEM_RESET`, as for granules) and leaves the range mapped but never used again (the profiler still counts it as reserved).
A granule handed back by an earlier trim may be passed to the kernel again when a later trim hands back more granules of its page.
Even a caller that has never allocated a slab object trims every page.
Free slots other threads still cache (until they flush, see above) and active bump pages of other threads keep their pages mapped until another trim.
A page that stays mapped gives every granule but its first (4 KiB, or the OS page when larger: 16 KiB on Apple Silicon) whose slots are all issued and free back to the kernel (`MADV_DONTNEED`, `MADV_FREE_REUSABLE` on Apple, `MEM_RESET` on Windows;
one call per run of adjacent granules), and the free slots touching those granules stay off every free list until the page's owner (or the thread adopting it) has no other free slot and no active page of that size class: it then takes all of that page's held-back slots before a new page is mapped.
Of a thread's pages with advised granules in a class, the one with the fewest is refilled first.
On Linux and Apple targets (`__linux__`, `__APPLE__`) with default VM slab allocation (no `PION_RT_MALLOC` override), allocations strictly larger than `256 KiB` (container backings, large managed objects such as `String`, and large file/pipe read buffers) use `mmap`/`munmap` with a bounded 4-slot (`<= 16 MiB` payload + header/prefix rounded to 16 KiB, or to the OS page where larger, per slot, best-fit `<= 1.5x`) LRU reuse cache that is drained by `pion_rt_trim()`, keeping steady-state and varying-size churn fast while preventing freed large buffers from accumulating as dirty `Malloc Large (empty)` regions under `libmalloc` deferred reclaim, or pinning arenas of a long-lived many-thread service once glibc raises its dynamic `M_MMAP_THRESHOLD`.
Zero-initialized large container backings (`Bytes::new` and `Map` table growth strictly larger than `256 KiB`) avoid redundant eager `memset` on OS zero pages: Windows and custom-allocator builds allocate via `PION_RT_CALLOC(1, bytes)`, while Linux / macOS `PION_LARGE_VM` skips `memset` on fresh anonymous `mmap` blocks and zeroes only recycled LRU cache hits.
On Linux, `void pion_rt_enable_thp(void)` (declared in `pion_rt.h`, called before the first slab allocation) opts the process into transparent huge pages for slab pages: it maps one slab region of up to 1 GiB of address space (`MAP_NORESERVE`) on a 2 MiB boundary, advised `MADV_HUGEPAGE`, from which slab pages are carved before any default reservation.
It maps nothing under any finite `RLIMIT_AS`, or unless `vm.overcommit_memory` reads `0` or `1` (strict overcommit, mode `2`, or a setting it cannot read).
When the kernel refuses that size, it halves it down to 8 MiB, then gives up and leaves the default reservations.
When the region cannot be trimmed or advised (a kernel without THP) or a slab reservation is already being carved, it unmaps the region again.
Only `pionc` calls it, from a constructor in `runtime/pion_cli.c` (`PION_NO_THP=1` uses the default slab `mmap` reservation without `MADV_HUGEPAGE`), since a short-lived compiler gains from fewer page faults while a long-lived program keeps the OS-page granule reclaim of `pion_rt_trim()`.
A program that never calls it maps and advises nothing differently and carries no extra code.
Custom allocator overrides retain their ordinary
small-block caching policy. On Wasm32 (and
native builds without the slab allocator), `pion_rt_trim` is a no-op (lowered
on demand to a 2-byte pure-Wasm internal helper with zero imports, and also
exported as a no-op in `pion_wasm_rt*.mjs`), so cross-platform code can call
`extern "C" fn ... = "pion_rt_trim"` without target-specific stubs.
On Wasm32, `pion_rt_trim_thread`, `pion_rt_allocator_stats` and `pion_rt_allocator_slab_classes` are provided as JS host imports in `pion_wasm_rt*.mjs` (no-op, zero-fill of `out[0..count-1]` and `0`, respectively, matching `std/os`).
Unlike `pion_rt_trim`, `pion_rt_trim_thread`, `pion_rt_allocator_stats`, and `pion_rt_allocator_slab_classes` (which are public runtime contracts), public raw pointer allocators (`pion_ptr_alloc`, `pion_ptr_free`), and package-level C stub namespaces (`pion_cli_*`, `pion_fs_std_*`, `pion_fs_test_*`, `pion_fs_cpath`, `pion_os_*`, `pion_proc_*`, `pion_tls_*`, `pion_term_*`, `pion_dial_*`, `pion_udp_*`, `pion_ioerr_*`), `extern "C"` declarations (including `#wasm_import("pion_rt", ...)` imports) cannot bind or export reserved `libpionrt.a` capability and internal ABI symbols (`E_RESERVED_RUNTIME_SYM`):
- World/OS I/O and clock entries: `pion_world_*`, `pion_tcp_*`, `pion_poll_*`, `pion_sleep_ms`, `pion_fs_mmap_ro`, `pion_fs_write_atomic_bytes`, `pion_clock_monotonic_us`, and any `world: true` runtime primitive C symbol;
- private RC, managed object allocation, concurrency, TLS, and raw string construction ABI entries: `pion_rc_*`, `pion_destroy_obj`, `pion_alloc`, `pion_alloc_uninit`, `pion_str_from_cstr`, `pion_tl_*`, `pion_enter_mt`, `pion_once_call`, `pion_scope_*`, `pion_spawn*`, `pion_mutex_*`, and `pion_chan_*`.

**All values passed across QBE IL / C ABI use uniform 64-bit slots (`l` in QBE, `int64_t` in C)** for Shape Polymorphism:
- `Int` (`i32`): sign-extended in 64-bit register (or `w` locally, `l` across generic boundaries).
- `Int64`: `int64_t` (`l`).
- `Double`: IEEE-754 bit-cast (`double` / `d`, boxed to `int64_t` bits in generic slots).
- `Bool` / `Byte` / `Char`: zero-extended in 64-bit slot (`0`/`1`, `0..255`, Unicode scalar `0x0000..=0xD7FF` or `0xE000..=0x10FFFF`);
  numeric casts `as Char` validate the truncated integer code point and deterministically map any out-of-range, negative, surrogate (`0xD800..=0xDFFF`), or floating-point `NaN`/`±Inf` value to `U+FFFD` (`65533`) on both Native and Wasm32, preserving the zero-extended Unicode scalar ABI invariant across 64-bit slots and compact 4-byte `Char` array/struct storage;
  `Int8`: sign-extended in 64-bit slot (`-128..127`).
- `Unit`: `0`.
- Non-generic payload-less `enum`s (`UnitEnum`, `pionc-v0.19`): 1-based 64-bit integer (`l` / `int64_t`) in `1..=N` (non-object, no ownership/RC);
  `Option[UnitEnum]` uses `0` for `None` and `1..=N` for `Some(Vk)` (non-object, no ownership/RC).
- Unboxed `<= 8 B` pure-scalar `val struct`s and pure-scalar tuples (`pionc-v0.41`): naturally-aligned fields (`Unit` 0B/a1, `Bool`/`Byte`/`Int8` 1B/a1, `Int`/`UInt`/`Float`/`Char`/`UnitEnum` 4B/a4, `Int64`/`UInt64`/`Double`/`Ptr` 8B/a8, and nested packed values up to depth 4) whose aligned total size is in `1..=8` bytes pack into a single canonical zero-padded 64-bit `l` register (non-object, no heap allocation, no RC);
  `Option[Packed<=4B]` and `Result[Packed<=4B, Packed<=4B]` pack into a single 64-bit `l` slot identically to `Option[S32]`/`Result[S32, E32]` (never null-niche, so all-zero values like `NodeId::{ id: 0 }` stay distinct from `None`).
- All heap objects (`String`, `Bytes`, `Array`, `Map`, plain `struct`, `> 8 B` or RC-bearing `val struct`/tuple, generic or payload-carrying `enum`, `Closure`, `Channel`, `Mutex`, `AtomicInt`): `PionObj*` (64-bit pointer, `l` in QBE).

### 4.1 Object Header (24 bytes, 8-byte aligned)
```c
typedef void (*PionDropFn)(void *payload);

typedef struct PionHeader {
    uint32_t owner_tid;        // Thread ID of creator; 0 = FROZEN/SHARED (atomic mode)
    uint32_t local_rc;         // Non-atomic RC used while owner_tid == current_tid
    _Atomic uint32_t shared_rc;// Atomic RC used once owner_tid == 0 (frozen)
    uint16_t type_tag;         // PionTag (String=1, Bytes=2, Array=3, Struct=4, Enum=5, Closure=6, Map=7, Channel=8, Mutex=9, Atomic=10)
    uint16_t flags;            // bit 0: FROZEN, bit 1: IMMORTAL, bit 2: SLAB, bit 3: DEEP_FROZEN, bits 4..7: 12-class slab id (Wasm32 uses bits 8..11), bit 12: DROP_MASK (0x1000, native hdr->drop_fn stores a raw 64-bit RC slot bitmask for slots 0..62), bit 13: DROP_OPS (0x2000, native hdr->drop_fn points to const PionTypeOps { drop, freeze }), bit 14: CLO_FREEZE (0x4000, legacy bootstrap compat), bit 15: NAMED_FN (0x8000, static named-fn closure header with canonical target symbol at payload +8)
    PionDropFn drop_fn;        // Nullable destructor for releasing child pointers
} PionHeader;                  // Total: 24 bytes (clean 8-byte alignment on arm64/x64)
```
Payload immediately follows `PionHeader`: `void* obj = (char*)hdr + sizeof(PionHeader)`.
Header recovery: `PionHeader* hdr = ((PionHeader*)obj) - 1`.

**Immortal static strings** (`.rodata` string literals): `flags = PION_FLAG_IMMORTAL | PION_FLAG_FROZEN`, `owner_tid = 0`. `pion_rc_inc` / `pion_rc_dec` return immediately in 1 branch — **ZERO heap allocation and ZERO `init` code for string literals!**
Each object names its literals `$pion_str_<key>_hdr` (the header) and `$pion_cstr_<key>` (NUL-terminated C strings, e.g. panic messages and file names).
Single-package and Wasm32 builds use a decimal 32-bit FNV-1a `<key>` and keep the data local to the object.
Native multi-package and per-unit builds emit it as `weak section ".rodata" data` with `<key> = h<32 lowercase hex>`, the first 128 bits of the SHA-256 of the literal's bytes, so the linker keeps one copy of each distinct literal across all objects: ELF `STB_WEAK` + `STV_HIDDEN` in its own `.rodata.<sym>` section (the other copies are reclaimed by `--gc-sections`), a Mach-O private-extern weak definition in `__TEXT,__const`, or a COFF `.rdata` COMDAT with `IMAGE_COMDAT_SELECT_ANY`.
`vendor/qbe` accepts `weak` data only in the default or a flagless `.rodata` section, never with `export`, `thread`, `common` or a quoted name.
The same builds emit the deterministic compiler-synthesized helpers as `weak function` (same linkage per object format), so a program carries one copy however many objects use them:
the value-key map helpers `$pion_vmap_{get_or,drop,freeze,new,grow,set,try_get,get,has,remove,clear,copy,keys}_vm_<K>_<V>`, and `$__pion_int_to_str_radix`, without a package prefix.
`<K>` and `<V>` encode package-qualified types, except that all concrete single-word RC values share `<V> = _ZO` (also for local helpers).
These helpers store one 8-byte word, dispatch freezing through the object header on native targets and leave `Option` construction to the caller of `try_get`.
Their bodies are a function of that name, so every object's copy is interchangeable;
single-package, Wasm32 and RC-site profiled (`--profile=rc`) builds keep them module-local, with the package prefix (`vm_` after `pkg_<name>_`) in multi-package Wasm32 builds.
Monomorphized generic instantiations (`$<base>__mono_<tags>`) follow the same rule, on Wasm32 too: multi-package and per-unit builds emit them as `weak function` (native RC-site profiled builds keep them local).
Their name is a function of the generic declaration and its type-argument tags (canonical classes and `Eq` dictionary slots included), and so is their signature;
copies of one name built by different packages may differ in body only where a canonical class lets them.
The Wasm32 linker keeps a weak name out of the per-package `p_<pkg>__` renaming and unit-local disambiguation, keeps the first definition in unit order, checks that every dropped copy has the same signature (a mismatch is an internal compiler error), and never makes a weak function an export or a DCE root.

### 4.1.1 `dyn Trait` Layout (compiler-emitted, no runtime symbols)
- A `dyn Trait` value is one 64-bit pointer (`l`) to a **16-byte fat-pointer box**, an ordinary RC object whose payload is `{ l data, l vtable }`: `data` is the concrete value in its uniform 64-bit slot (an object pointer, or an `Int`/`Bool`/`Double` bit pattern), `vtable` points to static read-only data.
  On native targets, `qbe_box_dyn` encodes slot-0 ownership directly in the header: `pion_alloc_uninit(16, 4 | 0x1000, 1)` (`w 4100, l 1`) for RC concrete values, `pion_alloc_uninit(16, 4, 0)` for non-RC scalar concrete values, and a branchless `cnel %tp_T, 0` `PION_FLAG_DROP_MASK` for erased generic `T` (so `pion_destroy` and `pion_rc_freeze` handle `data` directly without emitting `$pion_drop_dyn` or `$pion_freeze_dyn`);
  outside `--profile` sites, the two concrete cases are one compact constructor call, `pion_box2(4 | 1 << 4, data, vtable)` and `pion_box2(4, data, vtable)` (§4.2);
  Wasm32 makes the same calls as `__pion_rtw2_box2` (its `--profile` builds included), and only an erased generic `T` uses `pion_alloc_uninit(16, 4, $pion_drop_dyn)`.
- One vtable per (trait, concrete type) pair, emitted once per package: `data $pion_vtable_<pair> = align 8 { l is_obj, l freeze_fn, l m0, l m1, ... }` — `is_obj` is `1` when `data` is a heap object, `freeze_fn` is `0` on Wasm32 (and `$pion_rc_freeze` when `is_obj == 1` on native), then one entry per trait method in declaration order.
  Each entry is a thunk `$pion_dyn_wrap_<pair><member_suffix>(l %self_raw, ...)` that narrows `self` to the concrete ABI type (`w` / `d` / `l`) and calls the impl method.
  `<pair>` uses `qbe_mangle_pair(Trait, Type)` and `<member_suffix>` uses `qbe_mangle_member_suffix(method)` (`_M<len>_<rev>`): ordinary identifiers such as `Show` and `Point` yield `$pion_vtable_Show__Point` and `$pion_dyn_wrap_Show__Point_M4_show`, while underscore-boundary or qualified names fall back to the prefix-free `0P<len>_<enc>_N<len>_<enc>` encoding so distinct declarations never collide.
- On Wasm32, `$pion_drop_dyn(l box)` `pion_rc_dec`s `data` when `is_obj`. On native targets, `PION_FLAG_DROP_MASK` on slot 0 automatically drops and deep-freezes `data` whenever the `dyn` box is destroyed or frozen into a shared container.
- `Option[dyn Trait]` uses the **null niche**: `None` is the null pointer and `Some(d)` is the box pointer itself (no second allocation, no boxed `Option` wrapper).
- **Unboxed C-style unit enums (`pionc-v0.19`)**: Every non-generic `enum` whose variants all carry zero payload fields (`variants.length() > 0` and no type parameters) is represented directly as a 1-based 64-bit integer (`l`) in `1..=N` (variant `k` has value `k + 1`, never `0`). It is a non-object value (`is_obj == false`, zero heap allocation, zero static `$pion_enum_*_hdr` data, zero RC, zero `pion_deep_freeze`). `Option[UnitEnum]` preserves the zero-allocation **null niche** (`None = 0`, `Some(Vk) = k + 1`, `is_obj == false`). Unit enums are also hashable scalar keys in `Map[UnitEnum, V]` and composite value-key maps (`Map[(UnitEnum, Int), V]`). Supplying type arguments to a non-generic `enum` (e.g. `Color[Int]`) is rejected at type-checking (`E_TYPE_MISMATCH`).
- **2-variant null-niche enums (`NicheEnum`, `pionc-v0.23`)**: Every `enum` declaration (generic or non-generic) with **exactly 2 variants**,
  where one variant has 0 fields (`null_tag`) and the other has >=1 fields (`payload_tag`) — decided purely from the `EnumDecl` independent of `type_args`,
  so erased generic code (`%tp_T`) and monomorphized instantiations always share the exact same runtime layout — encodes the unit variant as `0` (null, zero allocation, zero static object,
  RC/freeze no-op) and the payload variant as a non-null heap (or static `Bool`) object **without an 8-byte tag word**, placing payload fields starting at byte offset `0` (`payload_offset = 0`,
  slot indices `0, 1, ...`, e.g. `enum Tree { Leaf; Node(Tree, Tree) }` allocates 16B payload + 24B `PionHeader` = 40B in the 40B slab vs 48B previously). Because `0` is occupied by the unit variant,
  `Option[NicheEnum]` uses the boxed `Option` representation (`PION_FLAG_DROP_MASK` with mask `2` on native;
  `$pion_drop_opt_obj` on Wasm32), keeping `Some(Leaf)` distinct from `None`.
- **Inline `val struct` payload fields (tagged enums)**: in a non-generic tagged `enum` (neither unit-only nor `NicheEnum`), a field whose type is a flat-eligible `val struct` (§4.1 `Array`) of `2..=8` slots with no RC slot is stored by value in the payload, taking its `8 * slots` bytes at its position instead of an 8-byte pointer (`Send(Key32, Frame)` is `[tag, w0, w1, w2, w3, frame]`, 48 B payload);
  later fields shift by those words, so their drop-mask bits and Wasm32 `$pion_drop_enum_<Name>` offsets follow the real slot of each RC field.
  Constructing a variant copies the words (the argument is borrowed, never retained), and a pattern binding such a field gets a copy: a stack copy when the binding never escapes, an owned heap box otherwise.
  Such enums are never stack-allocated as a whole; generic enums keep 8-byte pointer fields for every type argument.
- **Unified header-driven drop & freeze on native vs canonical drop helpers on Wasm32 (`pionc-v0.24+`)**:
  - **Native targets (`arm64_apple`, `amd64_sysv`, `arm64`, `amd64_win`, `arm64_win`)**: `pion_alloc` / `pion_alloc_uninit` interpret `PION_FLAG_DROP_MASK` (`0x1000`) and `PION_FLAG_DROP_OPS` (`0x2000`) in the `type_tag` argument, moving them into `PionHeader.flags` while preserving the remaining `type_tag` bits:
    1. Any `struct`, tuple, closure, `dyn Trait` box, boxed `Option`/`Result`, `NicheEnum`, or tagged `enum` variant whose RC object slots all lie within `0..=62` (both concrete and erased generic allocations, where generic sites compute the bitmask branchlessly from `%tp_T`;
       tagged enum variants shift payload slots by `+1` past the tag word) passes `type_tag | PION_FLAG_DROP_MASK` and the 64-bit RC slot bitmask directly in `drop_fn` — zero per-type drop or freeze functions are emitted, and `pion_destroy` / `pion_rc_freeze` / `pion_rc_immortalize` iterate the bitmask directly in C.
    2. Wide (`max(slot) >= 63`) structs/tuples/enums/closures and value-key maps (`vmap`) pass `type_tag | PION_FLAG_DROP_OPS` and a static `const PionTypeOps { drop, freeze }` table (`$pion_ops_slots_*` for fixed/1-TP wide slot sets, `$pion_ops_wide_*` with `ceil(N/64)` trailing `%tp_*` bitmask words for `>= 2`-TP wide erased generic shapes so descriptor count stays `O(1)` per shape instead of `2^N`, `$pion_ops_clo_*` for `>= 63`-capture polymorphic closures, and `$pion_vmap_ops_*` for value-key maps), so both destruction and recursive cross-thread deep-freeze dispatch uniformly from `PionHeader`.
    3. Objects with no RC slots (including immutable struct/tuple literals whose RC fields are statically `None` or `.rodata` immortal strings;
       structs with `mut` fields retain their drop descriptor) pass `drop_fn = 0` without either flag.
  - **Wasm32 target**: retains per-unit canonical drop functions (`$pion_drop_slots_<key>` with disjoint `dec` / `x_<hex>` / `w_<idx>` suffixes, `$pion_drop_enum_<Name>`, `$pion_drop_opt_obj`, `$pion_drop_dyn`, and dynamic `%tp_T`-selected slot drops) so Wasm32 P47-A slot-drop mask extraction (`0..=30`) works with zero Wasm runtime ABI change.
    Wasm32 stores an extracted slot mask in `drop_fn` as `-1 - mask` (`~mask`), which is negative and never collides with a positive function-table slot.
    Its `i64.const` takes 1 B of sLEB for masks `<= 63` instead of 5 B for `0x80000000 | mask`.
    `pion_rc_dec`, `pion_drop_s2` and both JS runtimes test `drop_fn < 0` and recover the mask as `~drop_fn` (runtime ABI v6).
    There is no `$pion_drop_struct_*` symbol on any target.
    `tests/lean/proofs/WaveAA3Drops.lean` proves the per-type and canonical drops perform the same ordered non-null `pion_rc_dec` sequence, and that a tag-only enum drop is observably equal to a null `drop_fn`.
- The dyn ABI is part of `PION_COMPILER_ABI_REV` `pionc-v0.10` (§6), so objects cached by older compilers are never linked against it.

### 4.1.2 `Strong[T]` / `Weak[T]` Layout (compiler-emitted, no runtime symbols)
- A `Weak[T]` value is the pointer to its **control block** `cb`, a 16-byte object from `pion_alloc_uninit(16, 4, 0)`: `+0 l alive` (`1` / `0`), `+8 l val` (`T` in its uniform 64-bit slot, `0` once dead). `drop_fn = 0`: freeing `cb` never releases `val`.
- A `Strong[T]` value is the pointer to a **strong cell**, an 8-byte object from `pion_alloc_uninit(8, 4, drop_fn)`: `+0 l cb`, owning one reference to `cb`. The cell's refcount is the number of `Strong` copies.
- `drop_fn` is one of two module-local functions (emitted only where used, the same on Native and Wasm32): `$pion_drop_strong_rc` when `T` is an RC object, `$pion_drop_strong_val` otherwise;
  erased generic code selects by `%tp_T`. Both store `alive = 0`, then `val = 0`, then release the old `val` (`_rc` only), then `cb`. That order makes re-entry safe: a `Weak` released or read from inside `val`'s own destructor finds a dead `cb` that the cell still holds.
- `Option[Strong[T]]` and `Option[Weak[T]]` use the null niche.
- `upgrade` / `is_alive` / `get` lower to `LSCall` builtins (never `LPure`): loads of `alive` are not merged or moved across statements.

### 4.2 Required Runtime C ABI Functions (`pion_rt.h`)
All symbols use `pion_` prefix and C calling convention (`arm64_apple` / `amd64_sysv`):

**Memory & Biased RC:**
- `void* pion_alloc(uint32_t payload_size, uint16_t type_tag, PionDropFn drop_fn);`
- `void  pion_rc_inc(void *obj);` (no-op if NULL or `PION_FLAG_IMMORTAL`;
  non-atomic `local_rc` when `owner_tid == pion_cur_tid()`, non-atomic `shared_rc` on frozen objects while the runtime is in single-threaded mode `g_pion_mt == 0`, else atomic `shared_rc`;
  an unfrozen object of another thread (`owner_tid != 0`, not the caller's tid, including a foreign thread whose tid is still lazily `0`) aborts with `rc on non-owning thread` and never touches `shared_rc`, whose `1 -> 0` drop would otherwise free an object its owner still holds)
- `void  pion_rc_dec(void *obj);` (no-op if NULL or `PION_FLAG_IMMORTAL`;
  non-atomic `local_rc` / single-threaded frozen `shared_rc`, atomic in multi-threaded mode;
  frees + calls `drop_fn` when total RC hits 0;
  aborts with `rc on non-owning thread` on another thread's unfrozen object, as `pion_rc_inc` does)
- `pion_rc_dec_xN` / `pion_rc_inc_xN` for `N` in 1–15 and 19–28 (ARM64 outside Windows only — compiler-called entry stubs, never declared in `pion_rt.h`): `mov x0, xN` then a branch to `pion_rc_dec` / `pion_rc_inc`, each in its own section (ELF) or atom (Mach-O), so a program links only the stubs it calls.
  They are hidden (ELF `.hidden`, Mach-O `.private_extern`): a call reaches them directly, never through a PLT entry whose lazy binding would clobber `x10`–`x15` first, and no shared object exports them.
- `pion_rc_dec_<reg>` / `pion_rc_inc_<reg>` for `<reg>` in `rax`, `rcx`, `rdx`, `rsi`, `r8`–`r11`, `rbx`, `r12`–`r15` (x86_64 ELF only — compiler-called entry stubs, never declared in `pion_rt.h`): `movq %<reg>, %rdi` then a jump to `pion_rc_dec` / `pion_rc_inc`, each in its own section, so a program links only the stubs it calls.
  They are hidden (ELF `.hidden`): a call reaches them directly, never through a PLT entry whose lazy binding may clobber registers that carry no argument, and no shared object exports them.
  `$pion_rc_dec` and `$pion_rc_inc` are reserved runtime symbol names: on ARM64 outside Windows and on x86_64 ELF the backend calls these stubs for them, so code that links its own definitions of the two (no `libpionrt`) must define the stubs too.
- `void  pion_rc_inc_mask(void *base, uint64_t mask);` (native only — never emitted on Wasm32, which calls the on-demand pure-Wasm `__pion_rtw2_rc_inc_mask(l base, l mask)` with the same slot semantics instead: batched bitmask RC increment over 8-byte pointer slots `((void **)base)[i]` for each set bit `i` in `mask`, hoisting thread ID lookup once across the batch;
  delegates to `pion_rc_inc` under `PION_PROF` or non-owner/shared objects;
  a slot holding another thread's unfrozen object aborts with `rc on non-owning thread`, as `pion_rc_inc` does.
  A heap struct update `T::{ ..b, f: v }` (non-generic;
  `b` is the variable with the most slots reading its same field, ties to the first, and needs `>= 4` such slots — `>= 5` on Wasm32, whose 2..4-slot structs keep the box-call constructor) copies those slots raw after `pion_alloc_uninit` — one `memcpy` of the whole payload (Wasm32: `memory.copy`) from `11` copied slots, otherwise 8-byte `loadl`/`storel` pairs — stores only the other slots, and retains the copied plus borrowed RC slots with one 63-slot-chunked mask call that leaves out owned overrides;
  `--profile` builds retain each copied slot with `pion_rc_inc` at its site)
- `void* pion_box1(uint32_t meta, uint64_t v0);` through `void* pion_box5(uint32_t meta, uint64_t v0, …, uint64_t v4);` (on Wasm32 the module's own `__pion_rtw2_box1..5`, built on demand from SSA templates like the other `__pion_rtw2_*` helpers, so a user `extern "C"` symbol named `pion_box<n>` stays the user's): compact constructors that allocate a 1..5-slot object, store `v0..` into its 8-byte slots and retain the borrowed ones, in one call instead of `pion_alloc_uninit` plus one store per slot plus one retain per borrowed slot.
  `meta = tag | drop_mask << 4 | rc_mask << 9`: `tag` (bits 0..3) is the header `type_tag` (`4` struct / tuple / `dyn Trait` box, `5` enum / `Option` / `Result`, `6` closure);
  `drop_mask` (bits 4..8) is the `PION_FLAG_DROP_MASK` slot bitmask stored in `drop_fn` (`0`: no flag, `drop_fn = 0`), on Wasm32 `drop_fn` is `0` for no mask and the slot-mask drop word `-1 - drop_mask` otherwise;
  `rc_mask` (bits 9..13) selects the slots retained after the stores, as `pion_rc_inc_mask` does (NULL and immortal slots are skipped), and may differ from `drop_mask`: a slot moved in is dropped but not retained.
  The compiler emits `call $pion_box1(w <meta>, l v0)`, for `n = 2..5` on native targets `call $pion_box<n>_r(l v0, …, w <meta>)` (below), and on Wasm32 `call $__pion_rtw2_box<n>(w <meta>, l v0, …)` for every heap struct literal without `..base`, boxed tuple, tagged or niche enum constructor whose payload is all 8-byte slots, concrete `Option::Some` / `Result::Ok` / `Result::Err` box, concrete `dyn Trait` box and escaping heap closure (slot 0 the code pointer, slots 1.. the captures, retained captures in `rc_mask`) of 1..5 slots whose drop is no mask or a constant mask;
  generic sites whose mask depends on `%tp_*`, wide drop ops and native `--profile` sites (which attribute each allocation and retain to its site) keep `pion_alloc_uninit` and per-slot stores.
  Wasm32 has no per-site profiling: its `--profile` builds call `__pion_rtw2_box<n>` too, a `runtime_mem` frame whose allocations and retains are charged to the caller.
  On Wasm32, generic `Option` / `Result` boxes keep `w_box2..4`, and enum payloads with inline multi-word `val struct` fields keep `pion_alloc_uninit` and per-slot stores.
  On Wasm32 the slot mask of the constructed variant replaces the drop function such a site named before (`$pion_drop_slots_*`, `$pion_drop_enum_*`, `$pion_drop_opt_obj`, `$pion_drop_res_*`, `$pion_drop_dyn`), as on native targets.
  `meta` is a constant below `2^14` (one `mov` on ARM64).
- `void* pion_box<n>_r(uint64_t v0, …, uint32_t meta);` (`n = 2..5`, native only, hidden on ELF and Mach-O): the fast path of the compact constructor with `meta` last, what the compiler calls for `n = 2..5` slots without a constant-meta entry below.
  It pops a slot of its size class in place when `meta < 512`, the program is single-threaded and the class has a free slot, and otherwise tail-calls the one cold slow path shared by every width, the slots still in their argument registers;
  `pion_box1` is the same fast path for one slot.
  `pion_box2..5` (meta first) stay as C ABI and older-compiler entries (the Stage 0 seed calls them) and only forward to `pion_box<n>_r`.
- `void* pion_box<n>_m<hex>(uint64_t v0, …);` (native only, hidden on ELF and Mach-O): constant-meta entries, each equal to `pion_box<n>(0x<hex>, v0, …)`, for the 16 most frequent `(n, meta)` pairs: `n = 2` with `0x0004`, `0x0005`, `0x0006`, `0x0014`, `0x0025`, `0x0034`, `0x0426`;
  `n = 3` with `0x0045`, `0x0065`, `0x0074`, `0x0c66`;
  `n = 4` with `0x0004`, `0x00e5`, `0x1ce6`;
  `n = 5` with `0x01e5`, `0x3de6` (4 lowercase hex digits).
  The compiler emits `call $pion_box<n>_m<hex>(l v0, …)` in place of `call $pion_box<n>_r(l v0, …, w <meta>)` for these pairs, which saves the `meta` load and one argument register (Win64 `n = 4, 5`: a stack argument) at each site;
  other pairs, Wasm32 and `--profile` sites are unchanged.
  Each entry loads `meta` into the register after the slots and branches to `pion_box<n>_r(v0, …, meta)`, whose first test sends `meta >= 512` (a borrowed slot) to the slow path;
  on Win64 `n = 4, 5` and on targets without an asm entry it is a small C function.
  Each is its own section (ELF, COFF) or atom (Mach-O), so a program links only the entries it calls.
- `void  pion_rc_dec_mask(void *base, uint64_t mask);` (native only — never emitted on Wasm32: batched bitmask RC decrement over 8-byte pointer slots `((void **)base)[i]` for each set bit `i` in `mask`, hoisting thread ID lookup once across the batch;
  delegates to `pion_rc_dec` under `PION_PROF` or non-owner/shared objects;
  a slot holding another thread's unfrozen object aborts with `rc on non-owning thread`, as `pion_rc_dec` does)
- `uint64_t pion_cur_tid(void);` (`1` while single-threaded (`g_pion_mt == 0`);
  otherwise the calling thread's non-zero biased-RC tid, lazily assigned to a foreign thread on first call.
  Native release inline RC (`inline_native_rc_ssa`) calls it at most once per invocation of a function with expanded RC sites, from an entry-block prologue that caches `%_rc_tid = pion_mt_flag ? pion_cur_tid() : 1`. Each expanded `pion_rc_inc` / `pion_rc_dec` site updates `local_rc` non-atomically iff `owner_tid == %_rc_tid` (thread-owned objects, single- and multi-threaded alike);
  the hit block addresses `local_rc` at a fixed offset from the object (no `phi` between counters), so the backend folds it into the load and store.
  Otherwise it first tests `PION_FLAG_IMMORTAL` (`flags`, in the same header as `owner_tid`) and skips immortal objects — string literals, `None`, unit enum variants, immortalized globals — with no call in single- and multi-threaded mode alike (the bit is monotonic, and this is the same plain read `pion_rc_inc` / `pion_rc_dec` make right after the same `owner_tid` miss);
  a non-immortal object calls `pion_rc_inc` / `pion_rc_dec`, which own the frozen `shared_rc` update (plain single-threaded, atomic multi-threaded), so no site loads `pion_mt_flag`.
  A decrement that would reach zero stores nothing and calls `pion_rc_dec` on the untouched header, which owns the drop and its multi-threaded `shared_rc == 0` guard.
  `--profile=rc` (`NO_INLINE_RC`) and Wasm32 never expand.)
- `void  pion_enter_mt(void);` (atomically publishes multi-threaded mode `g_pion_mt = 1` / `pion_mt_flag = 1` and deep-freezes all single-threaded roots deferred by `pion_rc_immortalize` before marking each root `PION_FLAG_IMMORTAL`, so every immortalized module-level global and its reachable subgraph has `owner_tid == 0` before any second thread starts while children populated during single-threaded execution are only frozen and remain reclaimable if later removed.
  External host threading contract: (1) sequential cross-thread handoffs — e.g. main-thread initialization followed by a single render/worker thread — may continue in single-threaded mode (`tid = 1`, including opaque unfrozen handles and subsequent `scope`/`spawn` launched after handoff) when no Pion frame is live and no `#thread_local` owner remains.
  If a thread has claimed tid `1` through `#thread_local`, the host must join that thread or equivalently synchronize with its full exit before resuming single-threaded work on another thread (§3.2).
  The next thread can then allocate before its first `#thread_local` read and keep tid `1` across that read and a later `pion_enter_mt()`.
  Without that synchronization, the host must complete the first `pion_enter_mt()` before handoff and before the `#thread_local` owner returns from its thread entry function or calls a thread-exit API.
  This requirement also applies to a detached `#thread_local` owner if the host has no equivalent way to synchronize with its full exit.
  (2) before multiple external non-`scope`/`spawn` host threads **concurrently** enter Pion code or concurrently manipulate Pion objects, the host **must** call `pion_enter_mt()` once during the single-threaded phase (concurrent calls return immediately without waiting for another thread's in-progress `pion_enter_mt()`);
  (3) once in multi-threaded mode, any handle shared across threads must be frozen via `pion_rc_freeze` before handoff;
  (4) the first single-threaded-to-multi-threaded `pion_enter_mt()` call binds tid `1` to the calling thread, unless another thread already owns it through a single-threaded `#thread_local` initialization (the caller then borrows tid `1` only to freeze the deferred roots and takes a fresh tid): if any thread currently has a live single-threaded Pion frame, that thread itself must perform the first `pion_enter_mt()` call (native release inline RC keeps `%_rc_tid = 1` cached in live single-threaded frames and unfrozen single-threaded objects held by or passed into such frames have `owner_tid == 1`, so no other thread may take tid `1` while a single-threaded Pion frame is live);
  when no Pion frame is live (for example during cold startup before the first FFI call), any host thread may make that call subject to the exit synchronization in (1).
  The single-threaded `#thread_local` owner's exit cleanup counts as Pion work and must not overlap other single-threaded work.
  If the owner begins exiting before the switch, the first `pion_enter_mt()` must wait until the host has synchronized with full exit as in (1).
  Neither the owner's exit cleanup nor a later host destructor may initiate that switch or assume it retains tid `1`.
  (5) a mutable `!Send` top-level binding published statically or initialized while single-threaded belongs to the thread holding tid `1`, like any other unfrozen object: after `pion_enter_mt()` other host threads must not read or write it, directly or through an exported function or callback (as no `spawn` body can);
  on native targets, every class-2 mutable `!Send` global slot carries an adjacent 8-byte ST-published flag at offset `+8` (value at offset `0`, flag `1` for static tables or ST publication and `0` for dynamic MT initialization), and every read loads through `pion_rc_mg_load(slot)`, which aborts with `wrong thread for global` before loading the value or touching any object header whenever `slot[1] != 0`, `g_pion_mt != 0`, and the caller's tid is not `1` (sequential single-threaded handoffs while `g_pion_mt == 0`, tid-`1` reads in multi-threaded mode, and reads of dynamically MT-initialized roots remain allowed);
  a read dominated by an earlier read of the same slot in the same function frame may reuse that load, as if the frame had written `let g = G` once (the slot never rebinds once initialized): the owner check runs at the first read of that region, so a frame that switches to multi-threaded mode between two such reads (for example a host thread that started in single-threaded mode and takes a fresh tid in `pion_enter_mt()`) is checked only at the first;
  reuse only drops the repeated dynamic check and grants no access: a non-owning thread must still not read or write the slot;
  top-level initializers never reuse a load;
  as defense in depth, any foreign-thread `pion_rc_inc` / `pion_rc_dec` (or mask form) on an unfrozen object still aborts with `rc on non-owning thread` rather than count it in `shared_rc` and free it under its owner;
  dynamic initialization after `pion_enter_mt()` immortalizes those roots, so exported functions may read them from any thread.
  A table that host threads read concurrently after a single-threaded warm-up and `pion_enter_mt()` must therefore be a `Send` binding (`ImmArray`, `ImmBytes`, an immutable struct, ...) or a private read-only `Array[T]` / `FixedArray[T]` / `Bytes` lookup table with a `Send` element type: both are still immortalized and deep-frozen by `pion_enter_mt()`. Foreign non-`scope` threads entering after `pion_enter_mt()` start with lazy `tls->tid == 0` until their first allocation/`pion_tls_mt()` call;
  RC/freeze checks require `cur_tid != 0` so a foreign thread never misidentifies a frozen `owner_tid == 0` object as thread-owned.)
- `uint64_t pion_tl_get(uint32_t *id_cell, uint64_t (*init_fn)(void), int32_t is_obj);` (`#thread_local let`, §3.2: returns the calling thread's value bits, borrowed.
  `*id_cell` (a per-binding `w 0` data word) gets a process-wide slot id on first use;
  the thread's slot table grows on demand.
  An unset slot is marked initializing, `init_fn` runs and returns the owned value as 64 bits (`w` zero-extended, `s` as its bit pattern in the low word, `d` as its bit pattern), and the slot stores it with `is_obj` (`0`/`1`) to drop it with `pion_rc_dec` at thread exit;
  a re-entrant read of an initializing slot, or any read after the thread's exit hook started, aborts.
  The compiler emits per binding `$pion_<pkg>tl_<name>_init` (`function l`) and `$pion_<pkg>tl_<name>_borrow` (`function <abi>`), which calls `pion_tl_get(l <sym>_slot, l <sym>_init, w is_obj)` and converts the borrowed bits back to the binding's ABI class (callers retain only on an ownership transfer;
  the name differs from the earlier +1 `_get` getter, so objects compiled for the two contracts fail to link together instead of mixing them). One per-thread exit hook, registered when a thread gets its biased-RC tid, releases `#thread_local` objects and then drains the slab, including under `PION_USE_SLAB == 0` sanitizer builds.
  Its data (`tl`, `tl_cap`, `tid`, slab) lives on the heap, since macOS may free a thread's `_Thread_local` block before other key destructors run.
  POSIX: a `pthread_key_t` created once on first registration (`pthread_once`;
  a failed `pthread_key_create` / `pthread_setspecific` aborts);
  Windows: a PE TLS callback in `.CRT$XLB` on `DLL_THREAD_DETACH`, which runs only on the exiting OS thread (never for fibers).)
- `void  pion_once_call(uint32_t *guard, void (*init_fn)(void));` (thread-safe, same-thread-reentrant one-time initializer used by native module/unit constant init guards;
  state `0` = uninitialized, `1` = done, `tid + 2` = initializing on that thread;
  module constant initializers must not spawn another thread that re-enters an exported entry point of the same package while initialization is in progress.)
- `void  pion_rc_freeze(void *obj);` (promotes `owner_tid` to 0 and moves `local_rc` into `shared_rc` before crossing thread boundary;
  recursively freezes `Map` keys/values, `Array` object/flat-struct elements, `PION_FLAG_DROP_MASK` RC slots via `pion_slots_foreach`, `PION_FLAG_DROP_OPS` values via `((const PionTypeOps *)hdr->drop_fn)->freeze(obj)`, and legacy `PION_FLAG_CLO_FREEZE` closures)
- `void  pion_rc_immortalize(void *obj);` (called by `init_consts` on every runtime top-level root except mutable `!Send` globals (§1), which native code publishes through a file-local `$__pion_mg_imm(obj, slot)` that calls `pion_rc_immortalize(obj)` when `pion_mt_flag` is already set — leaving `slot[1] == 0` — or records `slot[1] = 1` when published while single-threaded, and Wasm32 (one thread) stores as plain objects when their declarations alone establish mutability.
  Wasm32 still immortalizes runtime-initialized private `Array[T]` / `FixedArray[T]` / `Bytes` lookup candidates with `Send` elements regardless of their uses.
  The call marks a module-level heap constant `PION_FLAG_FROZEN | PION_FLAG_IMMORTAL` and ensures its reachable subgraph is race-free for cross-thread reads.
  On native targets, while the runtime is still single-threaded (`g_pion_mt == 0`) and `obj->owner_tid != 0`, immortalization is deferred: `obj` keeps `owner_tid = 1` with `local_rc = 0x40000000` and `PION_FLAG_DEFERRED_IMM` (preserving the `PION_FLAG_IMMORTAL => owner_tid == 0` invariant and avoiding `pion_adopt` / `pion_rc_freeze` contagion into single-threaded mutable globals), and `pion_enter_mt()` deep-freezes each deferred root's reachable subgraph via `pion_rc_freeze` — leaving children frozen and reclaimable rather than `PION_FLAG_IMMORTAL` — before setting `PION_FLAG_IMMORTAL` on the root itself.
  Once `g_pion_mt != 0` (or when `obj->owner_tid == 0`, and always on Wasm32 where `pion_rc_immortalize` runs eagerly), it immediately marks `obj` and its reachable `Array`/`Map` children `PION_FLAG_FROZEN | PION_FLAG_IMMORTAL` and freezes `DROP_MASK`/`DROP_OPS`/`CLO_FREEZE` children.)
- `uint64_t pion_rc_mg_load(const uint64_t *slot);` (private runtime read guard for native class-2 mutable `!Send` top-level global slots `{ value, st_owned }`;
  when `slot[1] != 0`, `g_pion_mt != 0`, and the calling thread's biased-RC tid is not `1`, aborts with `wrong thread for global` before reading `slot[0]` or any object header and without modifying RC;
  otherwise returns `slot[0]`.)
- `void  pion_rc_param_owner(void *obj);` (private entry check for a borrowed managed-object parameter of a bodied native `extern "C" fn` (§4.2): returns when `obj` is null, frozen (`owner_tid == 0`), immortal, or owned by the calling thread (tid `1` while single-threaded), otherwise aborts with `rc on non-owning thread`;
  reads only the header's `owner_tid`/`flags` and never modifies RC.)
- `void  pion_rc_slot_set(void *container, int64_t off, uint64_t val);` (private native store of an owned managed value into the RC slot at byte offset `off` of `container` (a struct field `s.f = v` or a boxed `mut` cell, offset 0):
  when `container` is frozen (`owner_tid == 0`) it first deep-freezes `val` via `pion_rc_freeze`, then stores `val` and releases the slot's previous non-null value via `pion_rc_dec`;
  native codegen emits it for every statically managed field type outside `--profile` site attribution, while Wasm32, `--profile` and erased generic `T` fields keep the inline adopt + load + store + `pion_rc_dec` sequence.)
- `void  pion_panic(const char *msg, const char *file, int32_t line);` (prints concise diagnostic to stderr and `abort()`/`_exit(1)`)
- `void  pion_set_panic_hook(PionPanicHook hook);` (`typedef void (*PionPanicHook)(const char *msg, const char *file, int32_t line)`: for embedders whose process has no visible stderr, such as a Windows `/SUBSYSTEM:WINDOWS` GUI;
  `NULL` clears.
  On the first panic, after the unchanged stderr line and before `abort()`, the hook is called once with the message, file and line (`pion_panic_oob` passes `index <i> out of bounds (len <n>)` and the runtime's own file and line);
  the first panic takes the hook out (one atomic exchange with `NULL`), so a panic inside the hook, or on another thread after the first, skips it.
  `pion_panic`, `pion_panic_oob` and the runtime's internal `pion_die` call `abort()` through a non-`noreturn` helper and end in a spin, so the return addresses of their frames and of the helper's frame lie inside their own functions, where `.pdata`/`.eh_frame` lookups find them (wrappers that call `pion_die` last, such as `pion_oom`, are not covered).)
- `void  pion_debug_assert(int32_t cond, void *msg_str, const char *file, int32_t line);`

**Math (`Double`):**
These seven wrappers, the runtime's only libm users, are defined in `runtime/pion_math.c`, archived as its own member `pion_math.o` of `libpionrt.a` and `libpionrt_cli.a` (`pion_math_prof.o` in `libpionrt_prof.a` / `libpionrt_cli_prof.a`), so a program links them only when it calls one.
ELF targets other than Windows link `-lm` as needed (`-Wl,--as-needed -lm -Wl,--no-as-needed`, or a plain `-lm` when the package's `flags` already leave `--as-needed` on): a program that never reaches libm carries no `DT_NEEDED libm.so.6`.
The state is set and restored by hand, not with `--push-state` / `--pop-state`, which Zig's linker driver (§6.1) rejects.
A runtime built as one object (`pionc`'s MSVC runtime object) compiles them into `pion_rt.c` with `-DPION_RT_WITH_MATH`.
- `double  pion_math_sqrt(double x);` (compiler builtin `math_sqrt`)
- `double  pion_math_abs(double x);` (compiler builtin `math_abs`)
- `double  pion_math_floor(double x);` (compiler builtin `math_floor`)
- `double  pion_math_ceil(double x);` (compiler builtin `math_ceil`)
- `double  pion_math_sin(double x);` (compiler builtin `math_sin`)
- `double  pion_math_cos(double x);` (compiler builtin `math_cos`)
- `double  pion_math_pow(double x, double y);` (compiler builtin `math_pow`)

**String (`PionString`: `{ int64_t len; char data[]; }` UTF-8, NUL-terminated):**
- `void*   pion_str_from_cstr(const char *s, int64_t len);` (with `len >= 0`, copies exactly `len` bytes, embedded NUL bytes included, into a fresh NUL-terminated string)
- `int64_t pion_str_len(void *s);`
- `int32_t pion_str_byte_at(void *s, int64_t idx);`
- `void*   pion_str_concat(void *a, void *b);`
- `void    pion_strbuf_push_slice(void *sb, void *s, int64_t lo, int64_t hi);` (used by `sb.write_string(s.slice(lo, hi))` / `sb.write_substr(...)` and deferred native `PirStrSpan` slices to append a substring without allocating an intermediate `String`;
  on native targets PIR eagerly bounds-checks eligible local `s.slice(lo, hi)` calls via `pion_str_slice_data`, feeds spans directly into `pion_strbuf_push_slice`, `pion_str_concat_spans`, and `pion_map_scalar_entry`, uses stack-allocated `alloc8 48` `PionStrBuf` scratch + `pion_strbuf_push_int` for `I32`/`I64.to_string()` parts of native string `+` chains that also hold a span or have more than 64 parts (other chains with such parts use `pion_str_concat_mix`), and moves dead same-scope RC locals directly into `Array.push` without redundant `pion_rc_inc`/`pion_rc_dec`;
  Wasm32 stays on the heap path)
- `void*   pion_str_concat_n(int64_t n, void **parts);` (single-allocation N-way string concatenation used for `>= 3` runtime string `+` parts;
  reads only `len` and the first `len` payload bytes of each part, never changes a part's reference count, and always returns a fresh NUL-terminated string)
- `void*   pion_str_concat_mix(int64_t n, const int64_t *parts, uint64_t ints);` (native string `+` chain of `2..64` parts with at least one built-in `I32`/`I64.to_string()` part and no span part;
  every slot is an `int64_t`: part `i` is that integer (an `I32` sign-extended) when bit `i` of `ints` is set, else the bits of a `PionString*` read like a `pion_str_concat_n` part;
  an `n` outside `0..64` dies with the over-long-string error before reading any slot;
  each integer is spelled in decimal exactly as `pion_int_to_str` would, once, into its own stack slot, and one fresh NUL-terminated string is allocated, without temporaries or reference count changes;
  longer chains take the span path (stack `PionStrBuf` scratch + `pion_strbuf_push_int`) and Wasm32 keeps `pion_str_concat_n` with `pion_int_to_str` temporaries)
  On native targets, 3–6 part `pion_str_concat_n` calls and 2–5 part `pion_str_concat_mix` calls go through on-demand compiler-synthesized helpers (`$__pion_str_c3`..`$__pion_str_c6` and `$__pion_str_m2`..`$__pion_str_m5`: `weak` in native multi-package/unit builds and local in single-package or `--profile=rc` builds, adding 0 B to `libpionrt.a`).
  Longer chains and Wasm32 keep inline `alloc8` calls.
- `int32_t pion_str_eq(void *a, void *b);`
- `int32_t pion_str_cmp(void *a, void *b);`
- `void*   pion_str_slice(void *s, int64_t start, int64_t end);`
- `void*   pion_int_to_str(int64_t v);`
- `void*   pion_double_to_str(double v);` (`d.to_string() -> String`)
- `int64_t pion_str_to_int(void *s, int32_t *ok_out);`
- `int32_t pion_str_starts_with(void *s, void *prefix);` (`s.starts_with(prefix) -> Bool`)
- `int32_t pion_str_ends_with(void *s, void *suffix);` (`s.ends_with(suffix) -> Bool`)
- `int32_t pion_str_contains(void *s, void *needle);` (`s.contains(needle) -> Bool`)
- `int64_t pion_str_index_of(void *s, void *needle);` (`s.index_of(needle) -> Int`)
- `void*   pion_str_trim(void *s);` (`s.trim() -> String`)
- `void*   pion_str_split(void *s, void *sep);` (`s.split(sep) -> Array[String]`)
- `void*   pion_str_replace(void *s, void *from, void *to);` (`s.replace(from, to) -> String`)
- `void*   pion_str_to_bytes(void *s);` (`s.to_bytes() -> Bytes`)

**Bytes (`PionBytes`: `{ int64_t len; int64_t cap; uint8_t *data; }` — mutable `!Send` heap byte buffer):**
- Storage (native C runtime): a `Bytes` the runtime allocates with at most `464` bytes (`512 - sizeof(PionHeader) - sizeof(PionBytes)`, the 512 B slab class) holds them in the same allocation, right after the `PionBytes` (`data == (uint8_t *)(b + 1)`, `drop_fn = NULL`, one allocation and one free);
  a longer one and one taken by `pion_strbuf_take_bytes` from a uniquely owned `StringBuilder` with a separate buffer
  (a shared or inline builder's bytes are copied like any new `Bytes`) point `data` at a separate buffer released by `drop_fn = pion_bytes_drop`, and one mapped by `fs_mmap_ro` on POSIX points it at the mapping, released by its own `drop_fn`.
  A new `Bytes` of length `0` has `data = NULL`;
  a `take_imm` receiver that is copied rather than stolen (an inline one included) keeps its `data` with `len = 0`.
- `void*   pion_bytes_new(int64_t len);` (`Bytes::new(len) -> Bytes`)
- `int64_t pion_bytes_len(void *b);` (`b.length() -> Int`)
- `int32_t pion_bytes_get(void *b, int64_t idx);` (`b[i] -> Byte`, bounds-checked)
- `void    pion_bytes_set(void *b, int64_t idx, int32_t val);` (`b[i] = val` where `val : Byte`, bounds-checked)
- `void*   pion_bytes_slice(void *b, int64_t start, int64_t end);` (`b.slice(start, end) -> Bytes`)
- `void*   pion_bytes_concat(void *a, void *b);` (`b.concat(other) -> Bytes`)
- `void*   pion_bytes_from_ptr(void *p, int64_t len);` (`bytes_from_ptr(p : Ptr, len : Int) -> Bytes`, allocates `len` bytes and copies from `p`; `len <= 0` returns empty `Bytes`)
- `void    pion_bytes_copy_to_ptr(void *b, int64_t src_off, void *dst, int64_t len);` (`bytes_copy_to_ptr(b : Bytes, src_off : Int, dst : Ptr, len : Int) -> Unit`, bounds-checked `memcpy` from `b[src_off .. src_off + len)` to `dst`)
- `void    pion_bytes_blit(const uint8_t *src_data, int64_t src_len, int64_t src_off, void *dst, int64_t dst_off, int64_t len);` (`Bytes::blit_to`, `BytesView::blit_to`, `Bytes::copy_from_string`, `Bytes::copy_from_fixed_array`, overflow-safe bounds-checked `memmove` with read-only `mmap` write check)

**Portable SIMD Vector & Quantized INT8 Matvec Primitives (P75-B; bounds-checked via `pion_panic_oob`, ARM64 NEON/SDOT + x86_64 AVX2/SSE2 + Wasm32 parity; lowered to 3 C/Wasm ABI entrypoints `pion_simd_i8_dot`, `pion_simd_i8_mv`, `pion_simd_f32` in optional standalone `libpionrt_simd.a` — `+0 B` in `libpionrt.a` and `+0 B` in non-SIMD binaries, auto-linked on demand when resolved, with on-demand file-local scalar QBE SSA fallback for `--emit-obj`/`--emit-staticlib`/`--emit-ssa`/`--emit-asm` or `PION_RT_SIMD_LIB=0|none`; all runtime C builds compile with `-ffp-contract=off` and zero scalar/vector FMA contraction; `pion_simd_f32` guarantees unfused bit-exact IEEE-754 parity on non-overlapping inputs across GCC/Clang ARM64 NEON, x86_64 AVX2, x86_64 SSE2, and non-profiled Wasm32 `+simd128` — `op=0` uses 4×4-lane `(a0+a2)+(a1+a3)` with optional 8-lane (`a0,a1`) and 4-lane (`a0`) remainder blocks, `(lane0+lane1)+(lane2+lane3)` horizontal sum, and sequential `((H+t0)+t1)+t2` tail; `op=5,6` use 2×4-lane `a0+a1` with optional 4-lane (`a0`) remainder block and the same horizontal sum and sequential tail; `pion_simd_i8_mv` accumulates full 32-bit integer row dot products including tail columns before single float conversion and scaling `(float)dot_i8 * (scales[r] * x_scale)` across all SIMD/Wasm32 backends when `out` and `scales` do not partially overlap (results when `out` and `scales` partially overlap are implementation-defined) — whereas scalar/JS fallbacks (such as non-SIMD targets, `PION_RT_SIMD_LIB=0`, and profiled Wasm32 host imports) have implementation-defined float reduction order):**
- `simd_dot_i8(a : Array[Int8], a_off : Int, b : Array[Int8], b_off : Int, len : Int) -> Int` (`pion_simd_i8_dot(..., a_is_bytes=0, ...)`)
- `simd_dot_i8_bytes(a : Bytes, a_off : Int, b : Array[Int8], b_off : Int, len : Int) -> Int` (`pion_simd_i8_dot(..., a_is_bytes=1, ...)`)
- `simd_matvec_i8_f32(out : Array[Float], out_off : Int, w : Array[Int8], w_off : Int, x : Array[Int8], x_off : Int, scales : Array[Float], s_off : Int, x_scale : Float, rows : Int, cols : Int) -> Unit` (`pion_simd_i8_mv(..., w_is_bytes=0, ...)`;
  4-row tiled, `out[out_off + r] = (float)dot_i8(&w[w_off + r*cols], &x[x_off], cols) * (scales[s_off + r] * x_scale)`)
- `simd_matvec_i8_bytes_f32(out : Array[Float], out_off : Int, w : Bytes, w_off : Int, x : Array[Int8], x_off : Int, scales : Array[Float], s_off : Int, x_scale : Float, rows : Int, cols : Int) -> Unit` (`pion_simd_i8_mv(..., w_is_bytes=1, ...)`)
- `simd_dot_f32(a : Array[Float], a_off : Int, b : Array[Float], b_off : Int, len : Int) -> Float` (`pion_simd_f32(op=0, ...)`)
- `simd_axpy_f32(dst : Array[Float], d_off : Int, x : Array[Float], x_off : Int, alpha : Float, len : Int) -> Unit` (`pion_simd_f32(op=1, ...)`; in-place aliasing safe)
- `simd_mul_f32(dst : Array[Float], d_off : Int, a : Array[Float], a_off : Int, b : Array[Float], b_off : Int, len : Int) -> Unit` (`pion_simd_f32(op=2, ...)`)
- `simd_add_f32(dst : Array[Float], d_off : Int, a : Array[Float], a_off : Int, b : Array[Float], b_off : Int, len : Int) -> Unit` (`pion_simd_f32(op=3, ...)`)
- `simd_scale_f32(dst : Array[Float], d_off : Int, x : Array[Float], x_off : Int, scale : Float, len : Int) -> Unit` (`pion_simd_f32(op=4, ...)`)
- `simd_mul_dot_f32(dst : Array[Float], d_off : Int, a : Array[Float], a_off : Int, b : Array[Float], b_off : Int, len : Int) -> Float` (`pion_simd_f32(op=5, ...)`;
  fused `v = dst[i]*a[i]; dst[i] = v; sum += v*b[i]`)
- `simd_axpy_dot_f32(dst : Array[Float], d_off : Int, a : Array[Float], a_off : Int, alpha : Float, b : Array[Float], b_off : Int, len : Int) -> Float` (`pion_simd_f32(op=6, ...)`;
  fused `v = dst[i]+alpha*a[i]; dst[i] = v; sum += v*b[i]`)

**RGBA8 Batch Rasterization Primitives (W1-B; on-demand zero-`libpionrt.a`-bloat dual-backend lowering: optional standalone `libpionrt_simd.a` with NEON / SSE2 + runtime AVX2 dispatch on Native linking builds — non-SIMD programs link `+0 B`, controllable via `PION_RT_SIMD_LIB` or `PION_RT_SIMD_LIB=0|none`, with automatic file-local scalar QBE SSA fallback for `--emit-obj`/`--emit-staticlib`/`--emit-ssa`/`--emit-asm` or when `libpionrt_simd.a` is absent — and fixed-width `+simd128` `v128` on Wasm32; packed `rgba : UInt = R | (G << 8) | (B << 16) | (A << 24)`):**
- `simd_fill_rgba8(dst : FixedArray[Byte], d_off : Int, n : Int, rgba : UInt) -> Unit`
- `simd_fill_rgba8_bytes(dst : Bytes, d_off : Int, n : Int, rgba : UInt) -> Unit` (same bounds checks + read-only `mmap` write trap)
- `simd_over_solid_rgba8(dst : FixedArray[Byte], d_off : Int, n : Int, rgba : UInt) -> Unit`
- `simd_over_rgba8(dst : FixedArray[Byte], d_off : Int, src : FixedArray[Byte], s_off : Int, n : Int) -> Unit`
- `simd_over_solid_mask_rgba8(dst : FixedArray[Byte], d_off : Int, mask : FixedArray[Byte], m_off : Int, n : Int, rgba : UInt) -> Unit`
- `simd_over_mask_rgba8(dst : FixedArray[Byte], d_off : Int, src : FixedArray[Byte], s_off : Int, mask : FixedArray[Byte], m_off : Int, n : Int) -> Unit`
- Exact channel arithmetic (`D(v) = (((v mod 65536) + 255) mod 65536) >> 8`): unmasked `(s + D(d * (255 - a))) mod 256`;
  masked `k = 255 - D(a * m)`, `D(d * k + s * m)` (including `m == 255`). All bounds, overflow-free `n <= (len - off) / stride`, `src`/`dst` partial-overlap, and `mask`/`dst` any-overlap checks execute via `pion_panic_oob` before any write (`dst` unmodified on panic);
  exact `src`/`dst` same-interval in-place and `src`/`mask` read-only overlap are permitted.

**4-Row Sparse-Strip Coverage & Alpha Flush Primitives (same on-demand zero-`libpionrt.a`-bloat dual-backend lowering: separate `pion_simd_strip.o` member inside `libpionrt_simd.a` — `+0 B` in `libpionrt.a` and `+0 B` in non-strip4 binaries including existing RGBA8/P75-B SIMD callers — with NEON / SSE2 / scalar + file-local scalar QBE SSA fallback on Native, and fixed-width `+simd128` `v128` with 0 host imports on Wasm32; strictly unfused 0-FMA IEEE-754 bit-exact on all non-NaN outputs across all backends; NaN payload/sign bits follow target IEEE-754 hardware):**
- `simd_strip_line4(loc : FixedArray[Float], acc : FixedArray[Float], lines : FixedArray[Float], line_off : Int, tile_left_x : Float, tile_top_y : Float) -> Int` (`pion_simd_strip_line4`): validates `loc.length() >= 16`, `acc.length() >= 4`, and `0 <= line_off <= lines.length() - 4` via `pion_panic_oob` before any write;
  accumulates one line segment `[p0_x, p0_y, p1_x, p1_y]` at `lines[line_off .. line_off + 4]` into 4×4 column-major `loc` and 4-row `acc` using the exact unfused `vello_common 0.3.0` Wasm `simd128` formula (`a = h * (((r * x_slope + base) + (l * x_slope + base)) * (-0.5) + px_rx)`, vertical-line `vmax_precise` `NaN`-safe for `0.0f * Inf`, no zero-height masking), returning winding direction (`0` when `p0_y == p1_y` or `p0_y - p1_y` is `NaN`, else `-1` or `1` from the sign bit of `p0_y - p1_y`). Aliasing `loc`/`acc`/`lines` is safe.
- `simd_strip_flush16(loc : FixedArray[Float], out : FixedArray[Byte], out_off : Int, acc : FixedArray[Float], even_odd : Bool, aliasing : Int, reset_loc : Bool) -> Unit` (`pion_simd_strip_flush16`): validates `loc.length() >= 16`, `0 <= out_off <= out.length() - 16`, and (when `reset_loc` is `true`) `acc.length() >= 4` via `pion_panic_oob` before any write;
  converts the 16 column-major `loc` floats to 16 alpha bytes at `out[out_off .. out_off + 16]` under non-zero (`even_odd == false`) or even-odd (`even_odd == true`) fill rules, saturating to pre-threshold integer `v ∈ [0, 255]` (with any `NaN` mapping to `v = 0`) before optional binary thresholding (`aliasing >= 0 ? (v >= aliasing ? 255 : 0) : v`, so `aliasing == 0` yields `255`). When `reset_loc` is `true`, broadcasts the pre-write snapshot of `acc[0..4]` into all 4 columns of `loc` (aliasing `loc == acc` is safe).
**`f32` Batch Lerp / Scaled-Sum / Floor-Sum Update Primitives (same on-demand zero-`libpionrt.a`-bloat dual-backend lowering: separate `pion_simd_f32.o` member (`runtime/pion_simd_f32.c`) inside `libpionrt_simd.a` — `+0 B` in `libpionrt.a` and `+0 B` in binaries that do not call them, including existing RGBA8 / P75-B / strip4 callers — with ARM64 NEON (`vrndmq_f32`), x86_64 SSE2 (bit-exact branch-free floor) + runtime-detected AVX2 (`vroundps`, never FMA) and C11 scalar, plus file-local scalar QBE SSA fallbacks (QBE `floor`) on Native, and fixed-width `+simd128` `v128` (`f32x4.floor`, no `relaxed-simd`) with 0 host imports on Wasm32; Wasm32 emits a kernel only when the module calls it):**
- `simd_lerp_f32(dst : Ptr, a : Ptr, b : Ptr, w : Ptr, n : Int) -> Unit` (`pion_simd_lerp_f32`)
- `simd_add_scaled_sum_f32(dst : Ptr, base : Ptr, l : Ptr, r : Ptr, k : Float, n : Int) -> Unit` (`pion_simd_add_scaled_sum_f32`)
- `simd_floor_sum_update_f32(dst : Ptr, base : Ptr, l : Ptr, r : Ptr, bias : Float, k : Float, subtract : Bool, n : Int) -> Unit` (`pion_simd_floor_sum_update_f32`)
- Exact IEEE-754 binary32 semantics for every lane `i < n`, each step rounded to nearest-even on its own (strictly 0-FMA on every backend;
  `-ffp-contract=off`), signed zeros and subnormals preserved, and any NaN result written as the canonical `0x7fc00000` on every backend: lerp `u = a[i] * (-w[i])` (`-w` flips only the sign bit), `v = a[i] + u`, `z = b[i] * w[i]`, `dst[i] = v + z` (never rewritten as `a + (b - a) * w`, also for `w[i] == 0`);
  scaled sum `dst[i] = base[i] + (l[i] + r[i]) * k`;
  floor-sum update `s = l[i] + r[i]`, `u = bias == 0.0f ? s : s + bias` (IEEE `==`, so `bias == -0.0f` also skips the add;
  implemented as `s + (-0.0f)`, which equals `s` bit-for-bit), `t = floor(u * k)` (toward `-Inf`, `-0.0f` kept), `dst[i] = subtract ? base[i] - t : base[i] + t` (implemented as `base[i] + (-t)` with `-t` a sign-bit flip, identical because IEEE-754 defines `x - y` as `x + (-y)`).
- Floating-point environment: on Native (both the `libpionrt_simd.a` kernels and the QBE scalar fallback) the bit-exact round-to-nearest-even and subnormal results assume the default IEEE-754 environment of the platform ABI (round-to-nearest-even, FTZ/DAZ off). Pion itself never changes the floating-point control register;
  C code calling into Pion through FFI must keep (or restore) that default environment.
  Wasm32 arithmetic is always round-to-nearest-even with subnormals.
- Memory: `n` counts `Float` elements;
  pointers need only 4-byte alignment (no padding or 16-byte alignment);
  `n == 0` touches no memory (null pointers allowed);
  `n < 0` calls `pion_panic_oob(n, 0)` before any access (Wasm32 also for `n > 2^30 - 1`, which no 32-bit memory can hold). Results equal the forward element-by-element loop `i = 0 .. n - 1` under any aliasing: inputs may overlap each other (e.g. `l == r`) and `dst` may equal any input (`dst == base` computes from the old lane values);
  when `dst` partially overlaps an input (`dst != p` and `|dst - p| < 4n`) every backend runs the forward scalar loop instead of the vector path.
  Raw `Ptr` arguments are not bounds-checked (`array_data_ptr` / `fixed_array_data_ptr` caller responsibilities apply). Rejected in `#verify` (`E_VERIFY_UNSUPPORTED`).
**Streaming IEEE CRC-32** (reflected polynomial `0xEDB88320U`, as in zlib):
- `simd_crc32_ieee_bytes(crc : UInt, b : Bytes, start : Int, end : Int) -> UInt` also accepts `ImmBytes`.
- `simd_crc32_ieee_imm_bytes(crc : UInt, b : ImmBytes, start : Int, end : Int) -> UInt` shares the same read-only, non-escaping ABI (`pion_simd_crc32_ieee_bytes`).
- Start with `0U` and pass the previous result unchanged for each subsequent slice (ASCII `123456789` gives `0xCBF43926U`).
  The checked slice `[start,end)` follows `simd_find_byte_bytes` bounds and panic rules, returning `crc` unchanged for an empty slice.
  Native links `pion_simd_crc32.o` on demand (PCLMULQDQ + SSE4.1, ARM CRC32 or slicing-by-8).
  Wasm32 and Native without the SIMD archive use scalar SSA without extra imports.

**Byte / Substring Search Primitives (same on-demand zero-`libpionrt.a`-bloat lowering: separate `pion_simd_bytes.o` member (`runtime/pion_simd_bytes.c`) inside `libpionrt_simd.a` — `+0 B` in `libpionrt.a` and `+0 B` in binaries that do not call them — with x86_64 SSE2 16-byte + runtime-detected AVX2 32-byte, ARM64 NEON 16-byte and C11 scalar kernels, plus file-local scalar QBE SSA fallbacks (`memchr` / `memcmp`) on Native; on Wasm32 the same SSA is injected once per module as a Wave P2 runtime template whose inner loops are fixed-width `+simd128` (`i8x16.eq` + `i8x16.bitmask`, no `relaxed-simd`) internal functions with 0 host imports, emitted only when the module calls a primitive):**
- `simd_find_byte_bytes(b : Bytes, start : Int, end : Int, byte : Int) -> Int` (`pion_simd_find_byte_bytes`) and `simd_find_byte_str(s : String, start : Int, end : Int, byte : Int) -> Int` (`pion_simd_find_byte_str`): the leftmost index in `[start, end)` holding `byte & 0xFF`, else `-1`.
- `simd_find_any2_bytes(b : Bytes, start : Int, end : Int, b0 : Int, b1 : Int) -> Int` (`pion_simd_find_any2_bytes`) and `simd_find_any2_str(s : String, start : Int, end : Int, b0 : Int, b1 : Int) -> Int` (`pion_simd_find_any2_str`): the leftmost index holding `b0 & 0xFF` or `b1 & 0xFF`, else `-1`.
- `simd_find_any3_bytes(b : Bytes, start : Int, end : Int, b0 : Int, b1 : Int, b2 : Int) -> Int` (`pion_simd_find_any3_bytes`) and `simd_find_any3_str(s : String, start : Int, end : Int, b0 : Int, b1 : Int, b2 : Int) -> Int` (`pion_simd_find_any3_str`): the leftmost index holding `b0 & 0xFF`, `b1 & 0xFF` or `b2 & 0xFF`, else `-1`.
- `simd_find_any4_bytes(b : Bytes, start : Int, end : Int, b0 : Int, b1 : Int, b2 : Int, b3 : Int) -> Int` (`pion_simd_find_any4_bytes`) and `simd_find_any4_str(s : String, start : Int, end : Int, b0 : Int, b1 : Int, b2 : Int, b3 : Int) -> Int` (`pion_simd_find_any4_str`): the leftmost index holding any of `{b0, b1, b2, b3} & 0xFF`, else `-1`.
- `simd_find_ascii_special2_bytes(b : Bytes, start : Int, end : Int, b0 : Int, b1 : Int) -> Int` (`pion_simd_find_ascii_special2_bytes`) and `simd_find_ascii_special2_str(s : String, start : Int, end : Int, b0 : Int, b1 : Int) -> Int` (`pion_simd_find_ascii_special2_str`): the leftmost index holding a byte `c` with `(uint8_t)c < 0x20 || (uint8_t)c >= 0x80 || c == (b0 & 0xFF) || c == (b1 & 0xFF)` (i.e. `(int8_t)c < 32 || c == c0 || c == c1`;
  `0x7F` DEL is not `< 32` unless passed as `b0` or `b1`), else `-1`.
- `simd_find_bytes(hay : Bytes, start : Int, end : Int, needle : Bytes) -> Int` (`pion_simd_find_bytes`) and `simd_find_str(hay : String, start : Int, end : Int, needle : String) -> Int` (`pion_simd_find_str`): the leftmost `i` in `[start, end - m]` with `hay[i .. i + m) == needle` (`m = needle.length()`);
  `start` for an empty needle, `-1` when `m > end - start` or there is no match.
  `m == 1` is the single-byte search;
  `m >= 2` prefilters candidate starts on the needle's first and last byte (32 bytes per step with AVX2, 16 with SSE2 / NEON / `simd128`), checks each candidate exactly, and once those checks have cost more than `4 * offset + 256` bytes finishes the rest of the range with the Two-Way algorithm (Crochemore-Perrin), so every backend is O(`end - start` + `m`) in the worst case (periodic inputs such as `a…a` against `a…ab`) with O(1) extra memory.
- Every backend returns the same index for the same arguments.
  Before any access, a null object calls `pion_panic_oob(start, 0)`, `start < 0 || start > len` calls `pion_panic_oob(start, len)` and `end < start || end > len` calls `pion_panic_oob(end, len)` (`len` of the haystack;
  a null needle `pion_panic_oob(0, 0)`).
  The `Bytes` forms also accept `ImmBytes` arguments (haystack and needle).
  Rejected in `#verify` (`E_VERIFY_UNSUPPORTED`).
- Inline zero-runtime-byte readers: `b.read_i8(off : Int) -> Int8` (bounds-checked `loadsb`) and `b.read_f32_le(off : Int) -> Float` (overflow-safe `len >= 4 && off <=u len - 4` bounds-checked little-endian IEEE-754 `loads`)
- `void*   pion_bytes_to_str(void *b);` (`b.to_string() -> String`)

**StringBuilder (`PionStrBuf`):**
- Storage (native C runtime): for a requested `cap <= 80`, the object and its buffer share one allocation in the 128 B slab class (`data == (char *)(sb + 1)`, `cap = 80`, `drop_fn = NULL`).
  The inline capacity of `80` bytes (`128 - sizeof(PionHeader) - sizeof(PionStrBuf)`) includes the trailing NUL.
  When the buffer outgrows that capacity, `pion_strbuf_grow` moves the contents to a separate heap buffer and sets `drop_fn = pion_strbuf_drop`.
  Like `pion_arr_reserve`, it passes `old_bytes == 0` to `pion_slab_raw_realloc` to copy the inline data without freeing it.
  For a requested `cap > 80`, the runtime allocates a separate buffer of `cap` bytes immediately and sets `drop_fn = pion_strbuf_drop`.
  A separate buffer can also start at `sb + 1`, so the runtime distinguishes the two layouts by `drop_fn`.
  On native 64-bit little-endian targets, an immutable, non-escaping `StringBuilder::new()` or `StringBuilder::with_capacity(k)` (constant `k <= 80`) local may be placed directly in a 128 B stack frame (`alloc8 128`): a 24 B `PionHeader` with `owner_tid = 0`, `local_rc = 0`, `shared_rc = 0`, `type_tag = 11` (`PION_TAG_STRBUF`), `flags = PION_FLAG_IMMORTAL` (without `PION_FLAG_FROZEN`), and `drop_fn = NULL`, followed by the 24 B `PionStrBuf` with `cap = 80` and `data = (char *)(sb + 1)`.
  On scope exit, if `drop_fn != NULL`, the generated epilogue indirectly calls `drop_fn(sb)` to release any grown heap buffer.
  For an immutable, non-escaping `StringBuilder::with_capacity(expr)` with a non-constant capacity expression, the compiler branches at run time on signed `cap <= 80` between the same 128 B stack frame and `pion_strbuf_new(cap)` (merged by `phi`, without marking the merged register immortal).
  On scope exit, it loads the `flags` halfword at `sb - 10`, checks `PION_FLAG_IMMORTAL` (`& 2`), and runs the `drop_fn` check for a stack buffer or `pion_rc_dec(sb)` for a heap buffer.
  The 128 B frame initialization and scope-exit drop checks are emitted through on-demand compiler-synthesized helpers (`$__pion_sb_stack_init`, `$__pion_sb_stack_drop`, and `$__pion_sb_dyn_drop`: `weak` in native multi-package/unit builds and local in single-package or `--profile=rc` builds, adding 0 B to `libpionrt.a`;
  `--profile=rc` keeps the dynamic heap branch inline for call-site attribution).
  Accordingly, `pion_strbuf_grow` and `pion_strbuf_drop` must distinguish inline from separate buffers solely by `drop_fn`, never by assuming the object resides in a slab.
  Wasm32 targets always heap-allocate `StringBuilder`.
- `void* pion_strbuf_new(int64_t cap);` (`StringBuilder()` / `StringBuilder::new()` requests `cap = 32`, and `StringBuilder::with_capacity(cap : Int) -> StringBuilder` passes `cap` directly)
- `void  pion_strbuf_push_str(void *sb, void *s);` (`StringBuilder::write_string(self, s : String) -> Unit`)
- `void  pion_strbuf_push_slice(void *sb, void *s, int64_t start, int64_t end);` (`StringBuilder::write_substring(self, s : String, start : Int, end : Int) -> Unit`;
  clamps `start` and `end` to `[0, s.length()]` and is a no-op when `start >= end`)
- `void  pion_strbuf_push_byte(void *sb, int32_t b);`
- `void  pion_strbuf_push_char(void *sb, int32_t cp);`
- `void  pion_strbuf_push_int(void *sb, int64_t v);`
- `void  pion_strbuf_push_double(void *sb, double v);` (`StringBuilder::write_double(self, d : Double) -> Unit`;
  writes the shortest round-trip IEEE-754 decimal form directly into `sb` without allocating a `String`)
- `double pion_str_slice_to_double(void *s, int64_t start, int64_t end, int32_t *ok_out);` (`StrView::to_double(self) -> Option[Double]`;
  parses the slice directly using Eisel-Lemire with exact fallback without allocating a substring)
- `void  pion_strbuf_push_buf(void *sb, void *other);` (`StringBuilder::write_builder(self, other : StringBuilder) -> Unit` and `StringBuilder::write_bytes(self, bs : Bytes | ImmBytes) -> Unit`;
  appends `other`'s bytes to `sb` in one bulk copy, safely handling `sb == other` self-concatenation including reallocation;
  `other` may be a `PionStrBuf` or a `PionBytes`, whose `{ len, cap, data }` layouts match, and only its `len` and `data` are read, so read-only `fs_mmap_ro` `Bytes` with `cap < 0` are accepted)
- `void  pion_strbuf_reset(void *sb);`
- `void* pion_strbuf_to_str(void *sb);`
- `void* pion_strbuf_to_bytes(void *sb);` (`StringBuilder::to_bytes(self) -> Bytes`; non-destructive copy directly into a fresh `Bytes` without an intermediate `String`)
- `void* pion_strbuf_take_bytes(void *sb);` (`StringBuilder::take_bytes(self) -> Bytes` and `StringBuilder::take_imm_bytes(self) -> ImmBytes`;
  deterministically resets `self.length() == 0` on all builders — including shared, frozen, or module-level immortal builders — matching `reset()`, independent of RC or target.
  The native runtime transfers the buffer and its capacity in O(1) without copying only when the builder is nonempty (`len > 0`), owns a separate buffer (`drop_fn != NULL`), and is uniquely owned (`owner_tid == cur_tid`, `cur_tid != 0`, `local_rc == 1`, `shared_rc == 0`, neither `FROZEN` nor `IMMORTAL`).
  The transfer leaves `data = NULL`, `len = 0`, and `cap = 0`, safe for all subsequent operations.
  Otherwise the native runtime copies the bytes and calls `pion_strbuf_reset(sb)`.
  An inline builder (`drop_fn == NULL`) always keeps its buffer with `data == (char *)(sb + 1)`, `cap = 80`, and `len = 0`.)
- `void* pion_bytes_to_imm(void *b);` (`Bytes::to_imm(self) -> ImmBytes` / `ImmBytes::from_bytes(b)`;
  O(1) `pion_rc_inc` zero-copy when `b->cap < 0` (`fs_mmap_ro`), single `pion_bytes_from_ptr` copy otherwise)
- `void* pion_bytes_take_imm(void *b);` (`Bytes::take_imm(self) -> ImmBytes`;
  traps with read-only mmap error if `b->cap < 0` (`fs_mmap_ro` — use `to_imm()` for O(1) zero-copy);
  otherwise deterministically resets `self.length() == 0` on mutable `Bytes`, O(1)-stealing the backing buffer when uniquely owned on current thread (`owner_tid == cur_tid`, `local_rc == 1`, `shared_rc == 0`, not `FROZEN`/`IMMORTAL`, `len > 0`, `!(cap > 64 && cap > 2 * len)`, and a separate buffer: `drop_fn == pion_bytes_drop`, never an inline `Bytes` of at most 464 bytes, whose `drop_fn` is `NULL`), else copying via `pion_bytes_from_ptr` and clearing `b->len = 0`;
  raw `Ptr`s obtained earlier via `bytes_data_ptr(b)` must not be used after `take_imm()`)
- `StringBuilder::length() -> Int` (reads `PionStrBuf.len` at offset 0)

**Array (`PionArray`: `{ int64_t len; int64_t cap; int32_t elem_is_obj; int32_t elem_stride; int64_t *data; }` — `elem_stride` at `+20`: `0`/`8` = 8-byte slots including `5..=8 B` packed `val struct`s/tuples, `1` = compact 1-byte `Bool`/`Byte`/`Int8` or `1 B` packed `val struct`/tuple slots with `elem_is_obj = 0`, `4` = compact 4-byte `Int`/`UInt`/`Char`/`Float` or `2..=4 B` packed `val struct`/tuple slots with `elem_is_obj = 0` (`2..3 B` rounded up to 4-byte stride), `16..=128` = flat inline `> 8 B` or RC-bearing 2..=16-field `val struct`s with `elem_is_obj` storing the RC object field bitmask where bit `k` is 1 iff slot `k` is an RC object pointer):**
- **Plain `struct` vs `val struct` array storage**: plain `struct`s (declared without `val`) are always heap reference objects and are **always** stored by 8-byte object pointer (`elem_is_obj = 1`, `elem_stride = 0`/`8`) in `Array[S]` / `FixedArray[S]` / `ImmArray[S]`, regardless of field count or whether any field is `mut`, preserving `physical_equal(es[0], es[0]) == true` across dev/`--release`, Native/Wasm32, `unit_mode`, and cross-package boundaries.
- **Compact `<= 8 B` packed `val struct` / tuple array storage (`pionc-v0.41`)**: pure-scalar `val struct`s and pure-scalar tuples whose aligned packed size is `1 B` use `elem_flags = 2` (`stride = 1`), `2..=4 B` use `elem_flags = 4` (`stride = 4`), and `5..=8 B` use `elem_flags = 0` (`stride = 8`), all with `elem_is_obj = 0`, zero heap boxing on element reads/writes, and `0 B` C runtime delta across Native and Wasm32.
- **Flat inline `Array[S]` / `FixedArray[S]` / `ImmArray[S]` eligibility**: **only** explicit `val struct`s (zero `mut` fields and every field `Send`) and the tuples of the next item (whose slots need not be `Send`) that are not `<= 8 B` register-packed and whose substituted type satisfies all of:
  1. **Field count & RC-field cap**: `2 <= N <= 16` (`elem_stride = N * 8` bytes in `16..=128`;
     single-field `val struct`s that exceed `8 B` or carry an RC field are pointer-stored as 8-byte slots), with RC-field limits preventing per-field RC bloat on large records:
     - `2..=6` fields: any mix of supported scalar, unit-enum, and concrete `Send` RC object fields (`elem_stride` in `16..=48`).
     - `7..=8` fields: at most 3 `Send` RC object fields (`elem_stride` in `{56, 64}`).
     - `9..=16` fields: pure primitive scalar / unboxed unit-enum fields only (`0` RC object fields, `elem_stride` in `72..=128`).
  2. **Explicit `val struct` immutability & `Send`**: declared `val struct` (guaranteed zero `mut` fields and all fields `Send`).
  3. **Supported field types**: every field must be a primitive scalar (`Int`, `Int64`, `UInt`, `UInt64`, `Double`, `Float`, `Bool`, `Byte`, `Int8`, `Char`), an unboxed unit enum (or `Option[UnitEnum]`), or (within the RC-field cap above) a concrete `Send` RC object (such as `String`, `ImmArray[T]`, another `Send` `struct`/`val struct`, or `Send` payload `enum`);
     `dyn Trait` and `Error` fields disqualify flat storage, and generic structs with type-parameter fields cannot be declared `val struct` (`E_NOT_SEND`, so only phantom type parameters can be `val struct`, and generic structs with type-parameter fields are never flat-stored). Nested sub-structs are stored as concrete 8-byte RC object pointers in their slot (bit `k` set in `elem_is_obj`).
  4. **Zero-boxing vs boxing accesses**: `arr[i].field`, `arr.push(S::{ ... })`, `arr[i] = S::{ ... }`, and a field-only local `let x = arr[i]` (borrowed inline when unaliased/unmutated, or stack-copied for pure-scalar 2..=16-field `val struct`s) operate with zero heap struct allocation;
     materializing the element as an escaping value (e.g. `let s = arr[i]` passed to a function, returned, or compared via `physical_equal`) allocates a fresh boxed copy of `S` on the heap (`let x = a[0]; physical_equal(x, x) == true`, `physical_equal(a[0], a[0]) == false`).
- **Flat inline tuple arrays (`Array[(T0, .., Tn)]`)**: a concrete tuple of `2..=8` elements that is not `<= 8 B` register-packed is stored flat exactly like a `val struct` with those fields (same slot types, RC-field cap and `elem_flags`, since a heap tuple has the struct slot layout), unless a slot is a type parameter, `dyn Trait`, `Error`, or an untyped `Option` / `Result`, which keeps 8-byte tuple pointers.
  `arr.push((a, b))`, `arr[i] = (a, b)` and `let (a, b) = arr[i]` read and write the slots in place with zero tuple allocation, and a pure-scalar element used only as a key of a value-key `Map` lookup or update is stack-copied.
- `void*   pion_arr_new(int64_t cap, int32_t elem_flags);` (`0` = 8B scalar, `1` = 8B RC object, `2` = 1B compact `Bool`/`Byte`/`Int8`, `4` = 4B compact `Float`/`Float32`/`Int`/`UInt`/`Char`, `> 4` = flat inline struct with `elem_stride = elem_flags & 0xFF` in `16..=128` and `elem_is_obj = elem_flags >> 8` RC field bitmask;
  on Native, bit 30 (`0x40000000`) may be OR'd into non-RC (`elem_is_obj == 0`) `elem_flags` to zero-initialize `data` — inline elements (`<= 456` bytes, below) with `memset`, a separate buffer via `pion_slab_raw_alloc_zero`, avoiding redundant `memset` on fresh anonymous OS pages for `> 256 KiB` buffers — and set `len = cap` when `cap > 0`;
  storage on the native C runtime: elements of at most `456` bytes (`cap * stride <= 512 - sizeof(PionHeader) - sizeof(PionArray)`, the 512 B slab class) live in the same allocation, right after the `PionArray` (`data == (int64_t *)(a + 1)`, one allocation and one free), with `drop_fn = NULL` unless `elem_is_obj != 0` (then `pion_arr_drop`, which releases the elements but never frees the inline bytes);
  an empty array (`cap <= 0`) of `<= 8 B` elements gets the 8 bytes every `PionArray` allocation reserves past the struct as its first slots (`data == a + 1`, `cap` = 1 for 8 B, 2 for 4 B, 8 for 1 B elements, `len == 0`, `drop_fn` as above), so `let xs = []; xs.push(x)` allocates once;
  an empty array of wider (flat `> 8 B`) elements has `cap == 0`, `data == NULL`, `drop_fn = NULL`;
  growth (`pion_arr_reserve`) starts at a capacity of at least 4 and doubles (`1 -> 4 -> 8 -> …`);
  larger arrays point `data` at a separate buffer released by `drop_fn = pion_arr_drop`, and growth past `cap` (`pion_arr_reserve`) moves inline elements to a separate buffer and sets `drop_fn = pion_arr_drop`;
  every `PionArray` allocation reserves at least 8 bytes past the struct, so `a + 1` lies inside the object and a separate buffer can never start there)
- `int64_t pion_arr_len(void *a);`
- `void    pion_arr_push(void *a, int64_t val);` (retains if `elem_is_obj`)
- `void*   pion_arr_push_flat_grow(void *a);` (slow-path grow for flat-stride arrays, returning `&data[len * stride]`)
- `int64_t pion_arr_get(void *a, int64_t idx);` (bounds-checked!)
- `void    pion_arr_set(void *a, int64_t idx, int64_t val);` (bounds-checked; retains new, releases old if `elem_is_obj`)
- `int64_t pion_arr_pop(void *a);`
- `void*   pion_arr_copy(void *a);`
- `void*   pion_arr_take_imm(void *a);` (`Array::take_imm(self) -> ImmArray[T]`;
  deterministically resets `self.length() == 0` on all arrays and targets;
  on native when uniquely owned on the current thread (`owner_tid == cur_tid`, `local_rc == 1`, `shared_rc == 0`, not `FROZEN`/`IMMORTAL`, `len > 0`), not heavily over-allocated (`!(cap > 64 && cap > 2 * len)`) and holding a separate buffer (never inline elements, `data == a + 1`), O(1)-steals the backing buffer without copying or element RC churn (`a->data = NULL; a->len = 0; a->cap = 0`);
  otherwise copies via `pion_arr_copy` and clears via `pion_arr_clear`;
  raw `Ptr`s obtained earlier via `array_data_ptr(a)` must not be used after `take_imm()`)
- `void    pion_arr_extend(void *dst, void *src);` (`dst.extend(src : Array[T]) -> Unit`;
  bulk-appends all elements of `src` to `dst` via a single capacity reservation and `memcpy`, safe on self-aliasing `xs.extend(xs)` and empty arrays, retaining RC elements and freezing adopted elements when `dst` is frozen for both 8B object arrays and flat inline RC `val struct` arrays)
- `void    pion_arr_clear(void *a);` (`arr.clear() -> Unit`; delegates to `pion_arr_truncate(a, 0)`)
- `void    pion_arr_truncate(void *a, int64_t new_len);` (`arr.truncate(new_len : Int) -> Unit`;
  no-op if `new_len >= len`, clamps `< 0` to `0`, releases RC elements in `[new_len..old_len)` for both 8B object arrays and flat inline RC struct arrays before setting `len = new_len`)
- `Array::is_empty() -> Bool` (inline `arr.length() == 0`, 0-byte runtime)
- `FixedArray::is_empty()`, `String::is_empty()`, `StringBuilder::is_empty()` and `Map::is_empty()` `-> Bool` (the same inline `length() == 0` load of the `len` word at offset 0, 0-byte runtime)
- `void    pion_arr_reverse(void *a);` (`arr.reverse() -> Unit`;
  in-place reverse for arrays with `elem_stride <= 64`, i.e. 8B/1B/4B elements and 2..=8-field flat structs;
  flat inline struct arrays with `elem_stride > 64` (`9..=16` fields) are lowered inline by the compiler via word-wise swaps and must not call `pion_arr_reverse`)
- `void*   pion_arr_join(void *a, void *sep);` (`arr.join(sep) -> String` for `Array[String]`)
- `void    pion_arr_sort_int(void *a);` (retained runtime ABI: ascending signed sort of an `elem_stride` 8 / 4 array, unsigned for stride 1;
  `.sort()` no longer calls it, but an explicit `extern "C"` declaration may (Wasm32 still materializes it on demand from `wasm_rt_ssa`).
  `arr.sort() -> Unit` for `Array[Int]` / `Array[Int64]` lowers to a call of a unit-local QBE introsort `$__pion_<pkg>isort<4|8>_arr(l %a)` for the element width (`compiler/src/core/sort_int.pion`),
  emitted once per unit that sorts and shared verbatim by Native and Wasm32 (`libpionrt.a +0 B`, `0 B` in units that do not sort):
  one pass that returns on non-decreasing input and reverses in place input that starts with a strict descent and never rises,
  else a pivot from a deterministic LCG (above 128 elements: nine consecutive LCG states in three groups of three, each giving an index mod n that may repeat, and the median of the three group medians;
  at `<= 128` elements: the median of three), branchless Lomuto partition, a sweep that moves out the run equal to the left neighbour's pivot,
  recursion on the smaller side (stack depth `O(log n)`), insertion sort at `<= 20` elements and heapsort past `2 * floor(log2 n)` levels (worst case `O(n log n)`);
  equal integers are indistinguishable, so the result is element-for-element the one `pion_arr_sort_int` gives)
- `void    pion_arr_sort_str(void *a);` (`arr.sort() -> Unit` for `Array[String]`)

**String-Keyed Hash Map (`PionMap` — open addressing FNV-1a, 64-bit value slots):**
- `void*   pion_map_new(int32_t val_is_obj);`
- `int64_t pion_map_len(void *m);`
- `void    pion_map_set(void *m, void *key_str, int64_t val);` (freezes the key and object value first when the map itself is frozen)
- `int32_t pion_map_has(void *m, void *key_str);`
- `int64_t pion_map_get(void *m, void *key_str);` (panics if missing; compiler pairs with `has` or returns Option)
- `void    pion_map_remove(void *m, void *key_str);`
- `void*   pion_map_copy(void *m);`
- Native `int64_t *pion_map_scalar_entry(map, data, len, whole)` probes a String-keyed scalar map (`Map[String, Int|Int64|UInt|UInt64|Double|Float|Bool|Byte|Char]`) without inserting.
  The key is the String `whole` (non-null;
  also matched by identity) or, with `whole == NULL`, the validated non-null byte span `(data, len)`. It returns a borrowed pointer to the value slot of a present key, which native code overwrites in place, or `NULL`;
  on `NULL` native code evaluates the value and inserts with `pion_map_set`, materializing a span key with `pion_str_from_cstr` only then.
  The stored key of a hit is the `key` field of the slot's `PionMapEntry` (16 bytes before the slot). The slot must not outlive the map or span any other operation on it.
- `void*   pion_map_keys(void *m);` (returns `PionArray` of `PionString*`)

**Concurrency (`pthread` backed, race-free):**
- `void*   pion_scope_begin(void);`
- `void    pion_scope_spawn(void *scope, void (*fn)(void *env), void *env);` (`env` is frozen & retained before pthread launch, released after `fn` returns;
  reaps already-finished worker threads before launching new ones so long-lived daemon scopes keep `O(concurrent_live_threads)` handles and memory;
  every `spawn` worker thread gets an 8 MiB stack on all platforms, matching the main thread — an explicit `pthread_attr_setstacksize` on every POSIX system (macOS secondary pthreads default to 512 KiB, glibc to `RLIMIT_STACK`, 2 MiB when unlimited;
  a failing `pthread_attr_init`/`setstacksize`/`pthread_create` is fatal, never a silent smaller stack), and an 8 MiB `_beginthreadex` reservation (`STACK_SIZE_PARAM_IS_A_RESERVATION`) on Windows)
- `void    pion_scope_end(void *scope);` (joins all spawned threads deterministically before returning!)
- `void*   pion_chan_new(int64_t cap, int32_t elem_is_obj);`
- `int32_t pion_chan_send(void *ch, int64_t val);` (returns 1 if sent, 0 if closed; freezes obj before enqueue)
- `int32_t pion_chan_try_send(void *ch, int64_t val);` (1 sent, 0 closed, -1 open and full, retains objects only on success)
- `int32_t pion_chan_recv(void *ch, int64_t *out_val);` (returns 1 if received, 0 if closed & empty)
- `int32_t pion_chan_recv_timeout(void *ch, int64_t timeout_ms, int64_t *out_val);` (`Channel::try_recv() -> Result[Option[T], Unit]` passes `timeout_ms = 0`;
  `Channel::recv_timeout(ms : Int64) -> Result[Option[T], Unit]` waits with a monotonic clock — retaining exact millisecond remainder and chunking waits at `<= 2^31-1` ms so every positive `Int64` up to `INT64_MAX` never overflows or truncates on Linux, macOS, or Windows — and wakes immediately on `send` or `close`;
  returns `1` → `Ok(Some(v))`, `0` → `Ok(None)` when closed & empty, `-1` → `Err(())` when open & empty/timed out;
  `ms <= 0` is non-blocking.
  On single-threaded Wasm32 hosts, buffered values (`Ok(Some(v))`), closed channels (`Ok(None)`), and `ms <= 0` (`try_recv()`) work on every host;
  a positive `ms` on an open empty channel waits via `Atomics.wait` on hosts that allow synchronous blocking (Node / Web Workers) and traps immediately without busy-waiting on hosts where `Atomics.wait` is unavailable or disallowed such as the browser main thread.)
- `int32_t pion_chan_try_drain(void *ch, void *dst_arr, int64_t max_n);` (`Channel::try_drain(dst, max) -> Result[Int, Unit]`: returns `n > 0` → `Ok(n)` after moving `n = min(count, max)` values onto `dst` under one lock (reserving `dst` once;
  `elem_stride` 1/4/8 arrays take the value as `pion_arr_push_owned` does, `elem_stride >= 16` flat `val struct` arrays copy the boxed fields, `pion_rc_inc_mask` the RC fields and drop the box), `0` → `Ok(0)` when open & empty or `max <= 0` (no lock), `-1` → `Err(())` when closed & empty;
  broadcasts `not_full` (still holding the lock, which keeps the code smaller) when it freed slots for blocked senders.
  The compiler forms the packed `Result[Int, Unit]` branch-free as `zext(r) + (r < 0)`. Wasm32 materializes it as pure-Wasm SSA (single-threaded, no host import);
  `pion_wasm_rt*.mjs` export it for `--profile=alloc`/`rc`.)
- `void    pion_chan_close(void *ch);`
- `void*   pion_mutex_new(int64_t init_val, int32_t val_is_obj);`
- `int64_t pion_mutex_lock(void *m);`
- `void    pion_mutex_set(void *m, int64_t new_val);`
- `void    pion_mutex_set_and_unlock(void *m, int64_t new_val);`
- `void    pion_mutex_unlock(void *m);`
- `void*   pion_atomic_new(int64_t init_val);`
- `int64_t pion_atomic_load(void *a);`
- `void    pion_atomic_store(void *a, int64_t val);`
- `int64_t pion_atomic_fetch_add(void *a, int64_t delta);`

**World Capabilities (passed via `PionWorld*`):**

*Path contract (every runtime file API below, incl. `pion_fs_mmap_ro` / `pion_fs_write_atomic_bytes`).* A path is the `String`'s UTF-8 bytes.
A path that is empty or holds an embedded NUL (`<prefix>\0<suffix>`) is refused while its length is still known — the call fails (`0` / `-1` / `Err` / `ok_out = 0` / empty listing) and never creates, reads, locks, renames or removes `<prefix>`;
the `const char *` entries (`pion_fs_mkdir_excl`, `pion_fs_mkdir_excl_status`, `pion_fs_rmdir`, `pion_fs_trylock`, `pion_fs_canon_path`) refuse `NULL`, and Pion code (`pionc`) passes them `pion_fs_cpath(str_data_ptr(path), path.length())`, never a bare `str_data_ptr(path)`. On POSIX the bytes reach the OS unchanged.
On Windows every path is converted strictly to UTF-16 (`MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS)`;
a 512-unit stack buffer, heap beyond) and only wide APIs are used: `_wfopen`, `_wstat64`, `_wmkdir`, `CreateDirectoryW`, `_wrmdir`, `_wchmod`, `GetFileAttributesW` / `GetFileAttributesExW`, `CreateFileW` (lock files and the `FILE_FLAG_OPEN_REPARSE_POINT` nofollow range read, which still rejects reparse points), `FindFirstFileW` / `FindNextFileW`, `MoveFileExW(MOVEFILE_REPLACE_EXISTING)` (rename and the atomic-write replace), `DeleteFileW`;
`fs_mkdir_p` starts creating after `X:\` or after a UNC `\\server\share\` prefix (either slash), keeps that prefix's separator, accepts an existing directory as success, and for the share itself (`\\server\share`, with or without the trailing separator) creates nothing and only checks that the server and share names are non-empty and `GetDiskFreeSpaceExW("\\server\share\")` succeeds;
`fs_read_range_nofollow` opens the path with `FILE_FLAG_OPEN_REPARSE_POINT` and then checks the opened handle (`GetFileInformationByHandle`: not a directory or reparse point, size equal to `expected_size`), so a junction or symbolic link is refused even for 0 bytes;
`pion_fs_write_atomic_bytes` creates its temporary `<path>.piontmp.<pid>.<seq>` with `CreateFileW(CREATE_NEW)` (an existing file of that name is never truncated or removed;
the next sequence number is tried, up to 16 names), writes it with `WriteFile` + `FlushFileBuffers`, then `MoveFileExW(MOVEFILE_REPLACE_EXISTING)`, removing only a temporary it created itself;
`fs_symlink` always fails (returns `0`) on Windows, while `fs_readlink` resolves reparse points / directory junctions via `GetFinalPathNameByHandleW` (returning the fully resolved absolute final path rather than POSIX's raw link target, and returning `Err` (`EINVAL`) for ordinary files or directories);
invalid UTF-8 (bad bytes, overlongs, encoded surrogates, truncated sequences) fails the call and is never replaced by U+FFFD.
Directory entries come back through `WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS)` and are then sorted by bytes like on POSIX;
an entry whose name is not valid UTF-16 (an unpaired surrogate) has no UTF-8 spelling and is omitted.
Process `argv` and `env_get` are UTF-8 on Windows too (see `pion_world_init` / `pion_world_env_get` below). Not yet covered on Windows (still ANSI / code-page dependent): subprocesses (`CreateProcessW` for `proc_exec*`;
`std/proc` is UTF-16 throughout), the console code page, and `\\?\` paths longer than `MAX_PATH` (260).

- `void*   pion_world_init(int argc, char **argv);` (POSIX: keeps `argv` as given.
  Windows: when the given `argc`/`argv` hold the CRT's own command line (same count and strings as `__argc`/`__argv`;
  MinGW passes `main` a copy), it ignores that ANSI-code-page `argv` and re-parses `GetCommandLineW()` with the UCRT `parse_cmdline` rules — `argv[0]` ends at the first unquoted space/tab, quotes toggle and there are no escapes in it;
  then `2n` backslashes + `"` give `n` backslashes and toggle quoting, `2n+1` give `n` backslashes + a literal `"`, `""` inside quotes gives a literal `"` and stays quoted, other backslashes are literal — converting each argument with `WideCharToMultiByte(CP_UTF8)` (an unpaired surrogate becomes U+FFFD) into one never-freed `malloc` block;
  kernel32 only, no `shell32` `CommandLineToArgvW`;
  on failure it falls back to the CRT `argc`/`argv`;
  an `argv` a host synthesized for an `--entry-symbol` / `--no-main` entry is kept as given)
- `int64_t pion_world_argc(void *w);`
- `void*   pion_world_argv(void *w, int64_t idx);`
- `void*   pion_world_args(void *w);`
- `void    pion_world_print(void *w, void *s);`
- `void    pion_world_println(void *w, void *s);`
- `void    pion_world_eprintln(void *w, void *s);`
- `void*   pion_world_read_line(void *w, int32_t *ok_out);` (`io_read_line(world) -> Option[String]`, strips trailing `\n` / `\r\n`, `None` on immediate EOF)
- `void*   pion_world_fs_read(void *w, void *path_str, int32_t *ok_out);` (`fs_read -> Result[String, String]`)
- `void*   pion_world_fs_read_strict(void *w, void *path_str, int32_t as_bytes, int32_t *status_out);` (`fs_read_if_exists(world, path) -> Result[Option[String], String]`, `fs_read_bytes_if_exists(world, path) -> Result[Option[Bytes], String]`;
  opens with `O_CLOEXEC | O_NONBLOCK | O_NOCTTY` on POSIX / `_wopen(_O_RDONLY | _O_BINARY | _O_NOINHERIT)` on Windows, verifies regular disk file `S_ISREG` / `_S_IFREG`, sets `*status_out = 1` + owned value on success, `0` + `NULL` strictly on `ENOENT` (distinguishing missing path from `ENOTDIR`/`EACCES` when inspecting ancestors on Windows), and `-1` + `strerror` on directories, FIFOs/devices, permission/path/IO errors, or size `> PION_MAX_CONTAINER_LEN`)
- `int32_t pion_world_fs_write(void *w, void *path_str, void *content_str);` (`fs_write -> Result[Unit, String]`)
- `void*   pion_world_fs_read_bytes(void *w, void *path_str, int32_t *ok_out);` (`fs_read_bytes -> Result[Bytes, String]`)
- `int32_t pion_world_fs_write_bytes(void *w, void *path_str, void *bytes_obj);` (`fs_write_bytes -> Result[Unit, String]`)
- `int32_t pion_world_fs_append(void *w, void *path_str, void *content_str);` (`fs_append -> Result[Unit, String]`)
- `int64_t pion_world_fs_mtime_ms(void *w, void *path_str);` (`fs_mtime_ms -> Int64`, `-1` if missing)
- `int32_t pion_world_fs_exists(void *w, void *path_str);`
- `int32_t pion_world_fs_is_dir(void *w, void *path_str);`
- `int32_t pion_world_fs_mkdir_p(void *w, void *path_str);`
- `const char* pion_fs_cpath(const char *data, int64_t len);` (`extern "C" fn c_fs_cpath(data : Ptr, len : Int64) -> Ptr`, called as `c_fs_cpath(str_data_ptr(s), s.length().to_int64())`: `data` when its `len` bytes are non-empty and NUL-free, else `NULL`;
  the same gate every runtime file API applies.
  It checks only those `len` bytes and returns a pointer borrowed from `data`: the caller guarantees `data[len]` is a readable terminating NUL (true for a Pion `String`) and keeps the owner alive until the `const char *` consumer it feeds returns)
- **`pionc`-only host helpers** (`runtime/pion_cli.c`, archived with `pion_rt.o` into `libpionrt_cli.a`, which links only `pionc` and `runtime/test_rt.c`;
  `libpionrt_cli.a` also carries the members of `libpionrt_simd.a` (`pionc` calls `pion_simd_find_str` itself), so `cc pionc.o libpionrt_cli.a -lm -lpthread` links a compiler on its own;
  never in `libpionrt.a`, so user programs pay 0 bytes for them and cannot link them.
  Building the compiler itself needs `PION_RT_LIB=<libpionrt_cli.a>`, as `scripts/bootstrap.sh` / `test-linux.sh` / `test-windows.sh` / `install.sh` do):
  - `int32_t pion_fs_mkdir_excl(const char *path);` (exclusive single-directory create, `0700` on POSIX / `_wmkdir` on Windows; `0` only when this call created it, else `-1`)
  - `int32_t pion_fs_mkdir_excl_status(const char *path);` (the same create, `0700` on POSIX / `CreateDirectoryW` on Windows, telling a taken name apart: `0` when this call created it, `1` when the name already exists (`EEXIST` / `ERROR_ALREADY_EXISTS`, a directory or a file), `-1` on any other failure (`NULL` / empty / invalid UTF-8 path, missing parent, no permission, no space);
    used by `pionc` for its temporary mirror and staging directories, which move on to a new name only on `1`)
  - `int32_t pion_fs_rmdir(const char *path);` (single empty-directory remove, `rmdir` on POSIX / `_wrmdir` on Windows; `0` on success, else `-1`)
  - `int64_t pion_fs_trylock(const char *path);` (non-blocking exclusive lock on `path`, created if missing and never removed: POSIX `open(O_CREAT|O_RDWR|O_CLOEXEC, 0600)` + `flock(LOCK_EX|LOCK_NB)`, Windows `CreateFileW(OPEN_ALWAYS)` + `LockFileEx(EXCLUSIVE|FAIL_IMMEDIATELY)`;
    a handle `>= 0`, or `-1` when held elsewhere;
    the kernel releases it when the holder exits or is killed)
  - `void    pion_fs_unlock(int64_t handle);` (unlocks — Windows `UnlockFileEx` — and closes a `pion_fs_trylock` / `pion_fs_lock` handle; the lock file stays)
  - `char*   pion_fs_canon_path(const char *path);` (native host path canonicalization returning a `malloc`-allocated NUL-terminated UTF-8 path, or `NULL` on error / symlink loop / dangling reparse point: POSIX fixed-point `realpath` + `lstat`/`readlink` preserving literal backslashes;
    Windows `GetFullPathNameW` + `GetFinalPathNameByHandleW` resolving relative paths, drive-root paths, junctions, symlinks, 8.3 short names and `SUBST`)
  - `int64_t pion_fs_lock(const char *path);` (blocking exclusive lock on `path`, created if missing and never removed: POSIX `open(O_CREAT|O_RDWR|O_CLOEXEC, 0600)` + `flock(LOCK_EX)` retried on `EINTR`, Windows `CreateFileW(OPEN_ALWAYS)` + `LockFileEx(EXCLUSIVE)`;
    a handle `>= 0` once acquired, `-1` on error;
    released with `pion_fs_unlock`, and by the kernel when the holder dies;
    serializes `pionc`'s CAS `index.tsv` updates)
  - `int32_t pion_fs_lstat_kind(const char *path);` (kind of `path` without following links: `0` confirmed missing — POSIX `lstat` `ENOENT`, Windows `ERROR_FILE_NOT_FOUND`/`ERROR_PATH_NOT_FOUND` — `1` regular file, `2` directory, `3` symlink / reparse point, `4` other, `-1` when the query fails (`EACCES`, `ENOTDIR`, `EIO`, access denied, NULL/empty/invalid path);
    `pionc` treats only `0` as missing when reading or removing the CAS index and removing staging directories)
  - `int32_t pion_cli_is_windows(void);` (`1` when `pionc` was built for a Windows x86_64 host, `2` for a Windows ARM64 host, else `0`;
    a compile-time fact `pionc` uses for host path rules such as backslash separators, never the spoofable `OS` environment variable)
  - `int32_t pion_cli_win_argc(void);` / `char* pion_cli_win_argv(int32_t idx);` (Windows UTF-8 CLI arguments via `GetCommandLineW` + `CommandLineToArgvW` + `WideCharToMultiByte(CP_UTF8, ...)`, returning `malloc`-allocated UTF-8 strings;
    `-1` / `NULL` on POSIX where `world_args` is already UTF-8)
  - `int32_t pion_cli_create_file_excl(const char *path, const char *data, int64_t len);` / `int64_t pion_cli_open_regular_rw_locked(const char *path);` / `char* pion_cli_read_fd_bounded(int64_t handle, int64_t max_bytes);` / `int32_t pion_cli_overwrite_fd_and_close(int64_t handle, const char *data, int64_t len, const char *old_data, int64_t old_len);` / `void pion_cli_close_locked_fd(int64_t handle);` / `int32_t pion_cli_dir_is_case_insensitive(const char *dir);` / `int32_t pion_cli_same_absent_name(const char *dir, const char *name_a, const char *name_b);` (race-free `--diag-compile` publication & path-equivalence helpers: `create_file_excl` checks `RLIMIT_FSIZE`,
    guards process-wide `SIGXFSZ` via refcounted mutex on POSIX, writes a short sibling temp `.pion-diag.<pid>.<seq>.tmp` and publishes via POSIX `link(2)` / Windows `MoveFileExW(..., 0)`,
    returning `0` created, `1` exists, `-1` IO/unsupported error;
    `open_regular_rw_locked` opens without following symlinks/reparse points and acquires an exclusive lock, returning handle `>= 0`, `-2` missing, `-3` non-regular/symlink/read-only conflict, `-4` replaced retry, `-1` IO error;
    `read_fd_bounded` returns `NULL` on IO error, `malloc`-allocated `"N"` on definite non-report content (empty, `> max_bytes`, extra bytes, NUL), or `malloc`-allocated `"V<content>"` on clean read — caller must `free` non-NULL returns;
    `overwrite_fd_and_close` checks `RLIMIT_FSIZE`, guards process-wide `SIGXFSZ` via refcounted mutex on POSIX, overwrites and truncates the locked fd/handle in place, and on failure performs best-effort rollback to `(old_data, old_len)` before unlocking and closing, returning `0` or `-1`;
    `dir_is_case_insensitive` queries macOS `pathconf(_PC_CASE_SENSITIVE)`, Linux `FS_IOC_GETFLAGS & FS_CASEFOLD_FL`, or Windows `GetFileInformationByHandleEx(FileCaseSensitiveInfo)`;
    `same_absent_name` returns `1` when two absent basenames resolve to the same entry in `dir` under that directory's real case and Unicode normalization rules — including NFC/NFD normalization on case-sensitive macOS APFS — `0` when confirmed distinct (pure-ASCII non-matching names return `0` in memory without syscalls), or `-1` if the directory probe could not execute)
  - `char*   pion_cli_uname_sm(void);` (POSIX `uname(2)` formatted as a `malloc`-allocated `"<sysname> <machine>"` matching `uname -sm`, or `NULL` on error / Windows where `pionc` falls back to MSYS `uname -sm`)
  - `int32_t pion_cli_linux_host_arch(void);` (compile-time Linux host architecture of this `pionc` build: `1` for `amd64_sysv`, `2` for `arm64`, `3` for `rv64`, else `0`;
    used for zero-subprocess native Linux host detection such as fast linker auto-probing)
  - `int64_t pion_cli_getpid(void);` (this process's id, `getpid` / `GetCurrentProcessId`; names `pionc`'s `.pion_ld.<pid>.<seq>` output staging directories and temp files)
  - `int64_t pion_cli_next_seq(void);` (process-wide, thread-safe, strictly increasing counter from `0` (`atomic_fetch_add` / `InterlockedIncrement64`): every call returns a value no other call of the process got;
    the `<seq>` of `pionc`'s staging and temporary directory names)
  - `char*   pion_cli_compiler_id(void);` (the running `pionc`'s semantic identity for CAS keys, §6 "Compiler Fingerprint": `malloc`-allocated `v1:<link id>:<runtime source id>`, or `NULL` on Windows or when either half is missing;
    the link id is the weak, empty `const char pion_cli_link_id[65]` that `pionc build` overrides with a strong QBE data definition whenever it links against `libpionrt_cli.a`, and the runtime source id is `PION_CLI_SRC_ID`, which `scripts/build-runtime.sh` compiles into `pion_cli.o`)
  - `char*   pion_cli_qbe_src_id(const char *path);` (the 64-hex source identity in the `"\nPION-QBE-SRC-ID:<hex>\n"` marker that `scripts/build-qbe.sh` compiles into `qbe` (`qbe --src-id` prints it), read from the binary at `path`;
    `NULL` on Windows, or when the marker is absent, ambiguous or unreadable)
  - `char*   pion_cli_sha256_file(const char *path);` (streaming raw-byte SHA-256 of any regular file with a 64 KiB buffer and O(1) memory, returning a `malloc`-allocated 64-char lowercase hex string or `NULL` on error/directory)
  - `char*   pion_cli_sha256_bytes(const void *data, int64_t len);` (raw-byte SHA-256 of `len` bytes starting at `data`, using runtime-dispatched x86_64 SHA-NI / little-endian ARMv8 SHA-2 with an 8-round-unrolled scalar fallback in `libpionrt_cli.a` only (`+0 B` in `libpionrt.a`);
    `data == NULL` or `len <= 0` hashes the empty byte sequence `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855` without dereferencing `data`;
    returns a caller-owned `malloc`-allocated 64-char NUL-terminated lowercase hex string, or `NULL` on allocation failure)
  - `int64_t pion_cli_path_change_ms(const char *path);` (`stat`-based `max(mtime_ms, ctime_ms)` on POSIX, `CreateFileW` + `FileBasicInfo` `max(LastWriteTime, ChangeTime)` at 100ns precision on Windows, or `-1` on error;
    used by the `cstub` compile-race guard to detect both content edits and preserved-`mtime` atomic renames)
  - `int64_t pion_cli_lpath_change_ms(const char *path);` (`lstat`-based `max(mtime_ms, ctime_ms)` on POSIX, `FILE_FLAG_OPEN_REPARSE_POINT` + `FileBasicInfo` `max(LastWriteTime, ChangeTime)` on Windows, or `-1` on error;
    detects symlink retargeting during compilation)
  - `char*   pion_cli_stat_fp(const char *path, int64_t racy_ms);` / `char* pion_cli_read_file_with_fp(const char *path, int64_t racy_ms);` / `char* pion_cli_sha256_file_with_fp(const char *path, int64_t racy_ms);` (POSIX `stat`/`fstat` fingerprint of a regular file as a `malloc`-allocated `"<s|r>:<dev>:<ino>:<size>:<mtime_ns>:<ctime_ns>"` (hex), `r` (racy) when the file changed less than `racy_ms` ago (at least 5 s when both timestamps have a zero nanosecond part) or after the current `CLOCK_REALTIME`, `s` (stable) otherwise;
    the `read`/`sha256` variants open once with `O_NONBLOCK | O_CLOEXEC | O_NOCTTY`, `fstat` before and after reading/hashing the same fd, and verify both `fstat` snapshots match and `size == bytes_read`: `pion_cli_read_file_with_fp` emits a header line of `s:<fp>` for stable files, `r:` for racy-but-consistent reads (so `--diag-compile` counts racy reads without a second `stat`), or empty on mismatch/non-regular/error, while `pion_cli_sha256_file_with_fp` keeps emitting a non-empty fingerprint only for stable `s:<fp>` files;
    `NULL` for a missing / non-regular path and always on Windows;
    backs the `hstat/` source-hash cache and `obj/<key>.osha` sidecars)
  - `void*   pion_cli_embed_read(const char *path, const char *root, int64_t cap);` (the file of an `include_str` / `include_bytes` call, §3.3, opened once and checked as the opened object: a regular file (`fstat` / `GetFileInformationByHandle`) whose final path (`F_GETPATH` on macOS, `/proc/self/fd` on Linux, `GetFinalPathNameByHandleW` on Windows, case- and separator-insensitive there) lies at or below `root`, of at most `cap` bytes, then read from that handle with a bound of `cap + 1` bytes;
    returns a `malloc`-allocated block, an `int64_t` byte count `n >= 0` followed by the `n` bytes, or a negative code alone: `-1` not found, `-2` not a regular readable file, `-3` outside `root`, `-4` over `cap`, `-5` final path unknown;
    `NULL` only when out of memory)
  - `char*   pion_fs_readlink(const char *path);` (single-hop POSIX `readlink` returning a `malloc`-allocated raw symlink target string or `NULL` on non-link/error;
    returns `NULL` on Windows for fail-closed handling;
    used by `cstub` multi-hop symlink chain race checking)
  - `int64_t pion_cli_fork_worker(void);` / `void pion_cli_exit_worker(int32_t code);` / `int32_t pion_cli_wait_worker(int64_t pid);` / `int64_t pion_cli_pipe(int32_t nonblock_write);` / `int32_t pion_cli_pipe_put(int64_t fd, int32_t v);` / `int32_t pion_cli_pipe_get(int64_t fd);` / `void pion_cli_fd_close(int64_t fd);` (POSIX copy-on-write unit-emit worker pool helpers used on multi-file builds with `nw >= 2` — gated on `>= 16 KiB` missed source when `nw < 8` to keep tiny builds fork-free — strictly gated on single-thread verification via `/proc/self/stat` field 20 on Linux or Mach `task_threads` on macOS, `fflush(NULL)`, `_exit()`, `FD_CLOEXEC` pipes, and fail-open serial fallback;
    disabled under `PION_NO_FORK_EMIT=1` and stubbed out on Windows;
    a full multi-file preparation (cold or unrecorded source set) forks the same workers before Pass 3 when they will emit the units anyway: each checks the bodies of its own files (and every file's generic declarations) on a copy-on-write snapshot of the Pass 1+2 checker, the build process merges their per-file facts (mutable-global writes, typed `#feff` rows, method-call resolutions, builtin requests), and each then emits the units it checked;
    while the workers check (before any unit is emitted or anything is published), any diagnostic, dead worker, constant cycle, or a thread boundary meeting a mutable global sends the build to the serial check, which reports exactly what it reports alone;
    once emission is handed to the workers, a unit a worker does not report is emitted by the build process from its own full check, as with the plain emit workers;
    disabled under `PION_NO_PAR_PASS3=1`)
    For workspace packages with at least 32 files, the driver may run constant initialization planning and mutable-global checks in two copy-on-write children alongside stub emission after Pass 3.
    This three-way split is disabled on Windows, with fewer than two workers, or when `PION_NO_FORK_EMIT=1`, `PION_STRICT_STUB=1`, `PION_SIG_TRACE_DEMAND=1` or `SIGCHLD=SIG_IGN` applies.
- `void*   pion_world_fs_list_dir(void *w, void *path_str);` (MUST return entries sorted lexicographically for deterministic builds!)
- `int32_t pion_world_fs_remove(void *w, void *path_str);` (for CAS LRU eviction; returns 1 on success)
- `void*   pion_world_fs_remove_strict(void *w, void *path_str, int32_t *status_out);` (`fs_remove_if_exists(world, path) -> Result[Bool, String]`;
  sets `*status_out = 1` + `NULL` when removed, `0` + `NULL` strictly on `ENOENT` (`Ok(false)`), and `-1` + `strerror` on directories, `ENOTDIR`, permission, or IO errors)
- `int32_t pion_world_fs_rename(void *w, void *old_path, void *new_path);` (for atomic concurrent CAS writes; returns 1 on success)
- `int64_t pion_world_fs_size(void *w, void *path_str);` (file size in bytes, or -1 if missing)
- `void*   pion_world_fs_lstat(void *w, void *path_str, int32_t *ok_out);` (`fs_lstat(world, path) -> Result[String, String]`, POSIX `lstat` formatted as `"<kind>|<size>|<exec01>|<mtime_ms>|<dev>"` where `<kind>` is `file`/`dir`/`link`/`other`, or `Err(strerror(errno))`)
- `void*   pion_world_fs_readlink(void *w, void *path_str, int32_t *ok_out);` (`fs_readlink(world, path) -> Result[String, String]`, dynamically grown POSIX `readlink`;
  on Windows resolves reparse points / directory junctions via `GetFinalPathNameByHandleW`)
- `int32_t pion_world_fs_symlink(void *w, void *target_str, void *linkpath_str);` (`fs_symlink(world, target, linkpath) -> Bool`)
- `int32_t pion_world_fs_chmod(void *w, void *path_str, int32_t mode);` (`fs_chmod(world, path, mode : Int) -> Bool`)
- `void*   pion_world_fs_read_range_nofollow(void *w, void *path_str, int64_t offset, int64_t length, int64_t expected_size, int32_t *ok_out);` (`fs_read_range_nofollow(world, path, offset : Int64, length : Int, expected_size : Int64) -> Result[Bytes, String]`;
  TOCTOU-safe `lstat` + `open(O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)` + `fstat` + `pread` loop, returns `Err("changed")` on any mismatch/symlink/size change)
- `void*   pion_world_env_get(void *w, void *name_str, int32_t *ok_out);` (`env_get(w, name) -> Option[String]`. POSIX: `getenv`. Windows: the name goes through the strict UTF-8 → UTF-16 path conversion (empty, embedded NUL or invalid UTF-8 → `None`) and the value is read with `GetEnvironmentVariableW` — a 512-unit stack buffer, re-read into a heap buffer of the reported size when larger — so an unset variable (`0` + `ERROR_ENVVAR_NOT_FOUND`) is `None` and a set-but-empty one is `Some("")`;
  the value is returned strictly as UTF-8 (`None` for an unpaired surrogate). It reads the live process environment, so `std/os` `env_set` / `env_unset` are visible;
  the CRT `getenv` cache is not consulted)
- `int64_t pion_world_clock_ms(void *w);`
- `int32_t pion_world_exec(void *w, void *argv_arr);` (`posix_spawnp` + `waitpid` on POSIX, with runtime-created sockets, pollers, pipes, and temporary file descriptors marked close-on-exec — atomically via `SOCK_CLOEXEC`/`accept4`/`pipe2`/`epoll_create1`/`eventfd`/`O_CLOEXEC`/`fopen("...e")` on Linux, lock-free via `POSIX_SPAWN_CLOEXEC_DEFAULT` + `posix_spawn_file_actions_addinherit_np` on macOS so spawned children inherit only open non-`FD_CLOEXEC` stdio fds `0..2` (matching Windows' stdio-only whitelist, whereas Linux inherits non-`FD_CLOEXEC` parent fds `>= 3`) alongside `kqueue()`/`FD_CLOEXEC` for external `fork`/`exec` callers, and `PION_SPAWN_LOCK()`+`FD_CLOEXEC` on other POSIX platforms;
  `STARTUPINFOEXA` + `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` on Windows explicitly whitelisting only deduplicated inheritable stdio handles — or `bInheritHandles = FALSE` when none are inheritable — paired with `WSA_FLAG_NO_HANDLE_INHERIT` / `HANDLE_FLAG_INHERIT = 0` on Winsock sockets so unrelated handles do not leak into `pion_world_exec` children;
  `std/proc` spawns separately;
  returns exit code)
- `void*   pion_world_exec_capture(void *w, void *argv_arr, int32_t *exit_code_out);` (`proc_exec_capture -> Result[String, String]`;
  uses the same Windows `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` stdio whitelist for `pion_world_exec_capture`/`pion_world_exec_capture_bytes`;
  `Ok(stdout)` if exit code == 0, else `Err("exit <code>: <stdout>")`)
- `void*   pion_world_exec_capture_bytes(void *w, void *argv_arr, int32_t *exit_code_out);` (`proc_exec_capture_bytes(world, argv : Array[String]) -> Result[Bytes, String]`;
  silences child stderr to `/dev/null`, preserves raw stdout bytes including `\0`, `Ok(bytes)` if exit code == 0 else `Err("exit <code>")`)
- `void*   pion_sha256_hex(void *s);` (pure SHA-256 hex digest for CAS cache keys!)

**FFI raw pointers, C callbacks, C variadic calls & zero-copy helpers (no `World`; compiler builtins → direct/inline QBE IR):**
- `extern "C" fn` link names: every `extern "C" fn` declaration (imported or exported, explicit `= "c_sym"` or defaulted to `name`) must use a non-empty unquoted QBE link symbol (`[A-Za-z._][A-Za-z0-9_.$]*`) as its link name (`E_PARSE` at declaration time otherwise).
  `#wasm_import("mod", "name")` module and field names remain free-form non-empty valid UTF-8 strings.
- `extern "C" fn name(fixed_params..., ..., vararg_params...) -> Ret [= "c_sym"]`: native C variadic ABI support.
  At least one fixed parameter is required before `...` (duplicate or leading `...` is a syntax error);
  trailing typed vararg parameters stay statically type-checked at call sites (or 0 trailing parameters, e.g. `fn foo(a : Int, ...) -> Int`). Emits QBE variadic calls `call $c_sym(fixed..., ..., varargs...)` with C default argument promotions (`Int`/`Bool`/`Byte` as `w`, `Int64`/`Ptr` as `l`, `Double` as `d`), satisfying Apple Silicon ARM64 Darwin PCS (all variadic args passed on the stack) and Linux x86_64 SysV ABI (register allocation + `%al` XMM count).
- `[pub] extern "C" fn name(p1 : T1, ...) -> Ret [= "c_sym"] { ... }`: exports a Pion function with C ABI under `$c_sym` (non-variadic;
  `Int`/`Bool`/`Byte`/`Char` as `w`, `Double` as `d`, `Int64`/`Ptr`/`UnitEnum` (`1..=N`, non-owned/no-RC)/`Option[UnitEnum]` (`0` = `None`, `1..=N` = `Some(Vk)`, non-owned/no-RC)/`String`/`Bytes`/heap objects as `l`, `Unit` as void). Incoming parameters use borrowed semantics (`is_owned = false`, no RC change on entry/exit);
  on native targets, each parameter whose resolved type is a managed object (exactly the types the backend retains and releases: `String`, `Bytes`, containers, non-packed structs/tuples/enums, boxed `Option`/`Result`, closures, `World`, ...) is checked on entry, before package initialization and before the body reads it, by `pion_rc_param_owner(p)`, which aborts with `rc on non-owning thread` when the handle is non-null, not frozen or immortal, and not owned by the calling thread (single-threaded mode counts every thread as tid `1`, so sequential handoffs pass;
  a foreign thread whose tid is still `0` never owns an unfrozen object), without changing any count;
  `Ptr`, scalars, packed `val struct`s/tuples/`Option`/`Result`, unit-only enums and their `Option` niches are never treated as objects, and Wasm32 (one thread) emits no check.
  The check covers only handles the C caller keeps alive and valid;
  raw pointers, native C data, and entering multi-threaded mode before concurrent calls (§4.2 `pion_enter_mt`) remain the host's contract;
  returned heap objects transfer ownership (`RC=1`) to the C caller (non-object `UnitEnum` and `Option[UnitEnum]` values carry no RC/ownership). `c_fn_ptr(target) -> Ptr` returns the C function pointer (`%t =l copy $<c_sym>`) for any in-scope `extern "C" fn` (or imported `pub extern "C" fn`).
- Zero-copy data pointers (inline QBE IR, 0 runtime bytes): `str_data_ptr(s : String) -> Ptr` (`s + 8`, NUL-terminated UTF-8), `bytes_data_ptr(b : Bytes) -> Ptr` (`*(b + 16)`), `array_data_ptr(a : Array[T] | FixedArray[T]) -> Ptr` (`*(a + 24)`), and `fixed_array_data_ptr(a : FixedArray[T]) -> Ptr` (`*(a + 24)`, contiguous slots: 1-byte compact slots for `Bool`/`Byte`/`Int8` and `1 B` packed `val struct`s/tuples, 4-byte compact slots for `Int`/`UInt`/`Char`/`Float` and `2..=4 B` packed `val struct`s/tuples, flat inline slots for eligible `> 8 B` / RC-bearing `val struct`s per §4.1 `Array`, and 64-bit slots — including `5..=8 B` packed `val struct`s/tuples and heap object pointers for plain `struct`s — otherwise).
  - **Static temporary-argument guard (`E_TEMP_DATA_PTR`) & slot pinning**: arguments to `*_data_ptr` must be a local variable or parameter, a recursive field-access chain rooted at one (e.g. `x.a.b`), an immortal string literal (for `str_data_ptr`), or a package/imported global constant.
    Passing any temporary expression (concatenation `a + b`, `make().field`, function call return value, array index `arr[i]`, string interpolation) is a compile-time error (`E_TEMP_DATA_PTR`, with a fix-it to bind to a local variable first). When a local binding's slot is passed (directly or via a field chain) to `*_data_ptr` anywhere in its lexical scope (including nested blocks, branches, loops, and expressions, respecting inner-scope shadowing), codegen pins that binding slot through the end of its owning scope, excluding it from Perceus-lite last-use early drop and move-out optimizations.
  - **Remaining caller responsibilities**: `*_data_ptr` returns an untracked raw `Ptr`;
    callers must not use the pointer after (1) `Array::push`/reallocation on the backing array, (2) reassigning the owning local or replacing a mutable field along the chain, or (3) escaping the pointer past the owning binding's lexical scope.
- Inline float pointer access (inline QBE IR, 0 runtime bytes): `ptr_read_f64(p : Ptr, off : Int64) -> Double`, `ptr_write_f64(p : Ptr, off : Int64, v : Double) -> Unit`, `ptr_read_f32(p : Ptr, off : Int64) -> Double` (`=s loads` + `exts`), `ptr_write_f32(p : Ptr, off : Int64, v : Double) -> Unit` (`truncd` + `stores`), and the exact single-precision `ptr_read_float(p : Ptr, off : Int64) -> Float` / `ptr_write_float(p : Ptr, off : Int64, v : Float) -> Unit` (a bare `=s loads` / `stores` with no `Double` round trip: the value stays in an FP register — x86_64 `movss`, ARM64 `ldr`/`str s<n>`, Wasm32 `f32.load`/`f32.store` — and every bit pattern, including NaN payloads, round-trips exactly).
  All six reject wrong arity (`E_ARITY_MISMATCH`), named arguments, and non-`Ptr` / non-`Int64` / wrong-precision operands (`E_TYPE_MISMATCH`;
  `Double` values need an explicit `.to_float()` for `ptr_write_float`);
  `Ptr`, `Float` and `Double` arithmetic stay rejected in `#verify`.
- Direct libm math builtins (inline QBE calls to `$cbrt`, `$tan`, `$asin`, `$acos`, `$atan`, `$atan2`, `$exp`, `$log`, `$round`, `$trunc`, 0 runtime bytes): `math_cbrt`, `math_tan`, `math_asin`, `math_acos`, `math_atan`, `math_atan2(y, x)`, `math_exp`, `math_log`, `math_round`, `math_trunc`.
- `StringBuilder::write_byte(b : Byte) -> Unit` (calls `$pion_strbuf_push_byte`), `StringBuilder::write_double(d : Double) -> Unit` (calls `$pion_strbuf_push_double`), and `StringBuilder::write_bytes(bs : Bytes | ImmBytes) -> Unit` (calls `$pion_strbuf_push_buf`, one bulk copy).
- `void*   pion_ptr_alloc(int64_t bytes);` (`ptr_alloc(bytes : Int64) -> Ptr`, zeroed; FFI boundary, always uses libc `calloc` regardless of `PION_RT_*` overrides)
- `void    pion_ptr_free(void *p);` (`ptr_free(p : Ptr) -> Unit`; FFI boundary, always uses libc `free` so host C `malloc`/`strdup` pointers can be freed safely)
- Optional custom allocator overrides for `runtime/pion_rt.c` (`PION_RT_MALLOC`, `PION_RT_CALLOC`, `PION_RT_REALLOC`, `PION_RT_FREE`, with optional `-include <hdr>` or `-DPION_RT_ALLOC_HEADER="<hdr>"`, passed via whitespace-split `PION_RT_EXTRA_CFLAGS` — e.g. `PION_RT_EXTRA_CFLAGS='-DPION_RT_ALLOC_HEADER="alloc.h" -DPION_RT_MALLOC=...'`, with globbing disabled and no shell quote-parsing for spaces — to `scripts/build-runtime.sh`): all four must be defined together (partial definition fails at compile time);
  default expands directly to libc `malloc`/`calloc`/`realloc`/`free` (`0 B` overhead). Applies to C runtime-owned allocations (slab chunks, large RC objects, `Array`/`Bytes`/`StringBuilder`/string-keyed `Map` backings, drop worklist, `scope`/`Channel`/internal scratch);
  `pion_ptr_alloc`/`pion_ptr_free` (including compiler-emitted value-keyed `Map[K, V]` slot tables, which allocate via `pion_ptr_alloc`/`pion_ptr_free`) and libc `getline` buffers intentionally stay on libc.
- Inline raw pointer offset & load/store builtins (inline QBE IR, 0 runtime bytes; `$pion_ptr_*` C symbols remain exported in `libpionrt.a` for C ABI compatibility):
  - `ptr_offset(p : Ptr, off : Int64) -> Ptr`: returns `NULL` when `p == NULL` on all targets (Native & Wasm32), otherwise `(byte*)p + off` (folds `off == 0` to `p` directly).
  - `ptr_read_ptr(p : Ptr, off : Int64) -> Ptr` / `ptr_write_ptr(p : Ptr, off : Int64, v : Ptr) -> Unit`
  - `ptr_read_u8(p : Ptr, off : Int64) -> Int` (zero-extended `0..255`) / `ptr_write_u8(p : Ptr, off : Int64, v : Int) -> Unit` (truncates to low 8 bits)
  - `ptr_read_i32(p : Ptr, off : Int64) -> Int` (sign-extended) / `ptr_write_i32(p : Ptr, off : Int64, v : Int) -> Unit`
  - `ptr_read_i64(p : Ptr, off : Int64) -> Int64` / `ptr_write_i64(p : Ptr, off : Int64, v : Int64) -> Unit`
- `void*   pion_cstr_to_str(void *cstr);` (`cstr_to_str(p : Ptr) -> String`, owned copy; `""` for NULL)

**POSIX TCP & time (explicit `World` first argument; IPv4, `"localhost"` = `127.0.0.1`; `-1` on error with `errno` preserved):**
- `int32_t pion_tcp_listen(void *w, void *host, int32_t port);` (`tcp_listen(w, host : String, port : Int) -> Int`; `""`/`"0.0.0.0"` = any, port 0 = ephemeral)
- `int32_t pion_tcp_local_port(void *w, int32_t fd);` (`tcp_local_port(w, fd : Int) -> Int`)
- `int32_t pion_tcp_accept(void *w, int32_t listen_fd);` (`tcp_accept(w, listen_fd : Int) -> Int`; sets `TCP_NODELAY` and `SO_NOSIGPIPE` where available)
- `int32_t pion_tcp_connect(void *w, void *host, int32_t port);` (`tcp_connect(w, host : String, port : Int) -> Int`; sets `TCP_NODELAY` and `SO_NOSIGPIPE` where available)
- `void*   pion_tcp_read(void *w, int32_t fd, int32_t max_bytes);` (`tcp_read(w, fd : Int, max_bytes : Int) -> String`; `""` at EOF or error)
- `int32_t pion_tcp_write(void *w, int32_t fd, void *data);` (`tcp_write(w, fd : Int, data : String) -> Int`, bytes written; writes all or returns `-1`)
- `int32_t pion_tcp_shutdown_write(void *w, int32_t fd);` (`tcp_shutdown_write(w, fd : Int) -> Int`;
  native-only: half-closes the write side with FIN — `SHUT_WR` on POSIX, `SD_SEND` on Windows — returning `0` on success or `-1` on error;
  returns `-1` on Wasm32 hosts)
- `void    pion_tcp_close(void *w, int32_t fd);` (`tcp_close(w, fd : Int) -> Unit`)
- `void    pion_sleep_ms(void *w, int32_t ms);` (`sleep_ms(w, ms : Int) -> Unit`)

**Non-blocking sockets & readiness polling (explicit `World` first argument; kqueue on macOS, epoll on Linux; IO returns `>= 0` bytes/fd, `-2` for `EAGAIN`/`EWOULDBLOCK`, or `-1` on error; `Bool` returns are zero-extended from C `int32_t` 0/1 to 64-bit slots; poll event masks: `1` READ | `2` WRITE | `4` ERR/HUP/EOF; `poll_ctl` ops: `1` ADD, `2` MOD, `3` DEL):**
- `int32_t pion_tcp_listen_reuse(void *w, void *host, int32_t port);` (`tcp_listen_reuse(w, host : String, port : Int) -> Int`; enables `SO_REUSEPORT` for multi-worker accept)
- `int32_t pion_tcp_set_nonblock(void *w, int32_t fd, int32_t enable);` (`tcp_set_nonblock(w, fd : Int, enable : Bool) -> Bool`)
- `int32_t pion_tcp_accept_nb(void *w, int32_t listen_fd);` (`tcp_accept_nb(w, listen_fd : Int) -> Int`; sets `O_NONBLOCK`, `TCP_NODELAY`, and `SO_NOSIGPIPE` where available)
- `int32_t pion_tcp_read_nb(void *w, int32_t fd, void *sb, int32_t max_bytes);` (`tcp_read_nb(w, fd : Int, sb : StringBuilder, max_bytes : Int) -> Int`; appends into `sb`)
- `int32_t pion_tcp_write_nb(void *w, int32_t fd, void *data, int32_t offset);` (`tcp_write_nb(w, fd : Int, data : String, offset : Int) -> Int`)
- `int32_t pion_tcp_write_buf_nb(void *w, int32_t fd, void *buf, int32_t offset);` (`tcp_write_sb_nb(w, fd : Int, sb : StringBuilder, offset : Int) -> Int`, `tcp_write_bytes_nb(w, fd : Int, data : Bytes, offset : Int) -> Int`, `tcp_write_imm_bytes_nb(w, fd : Int, data : ImmBytes, offset : Int) -> Int`;
  zero-copy non-blocking send from a `StringBuilder`/`Bytes`/`ImmBytes` backing buffer;
  returns `-1` on Wasm32)
- `int32_t pion_poll_create(void *w);` (`poll_create(w) -> Int`)
- `int32_t pion_poll_ctl(void *w, int32_t pfd, int32_t op, int32_t fd, int32_t events);` (`poll_ctl(w, pfd : Int, op : Int, fd : Int, events : Int) -> Bool`)
- `int32_t pion_poll_wait(void *w, int32_t pfd, void *out_fds, void *out_events, int32_t max_events, int32_t timeout_ms);` (`poll_wait(w, pfd : Int, out_fds : Array[Int], out_events : Array[Int], max_events : Int, timeout_ms : Int) -> Int`)
- `void    pion_poll_close(void *w, int32_t pfd);` (`poll_close(w, pfd : Int) -> Unit`)
- `int64_t pion_poll_wakeup_open(void *w);` (`poll_wakeup_open(w) -> Int64`;
  native-only: opens a non-blocking cross-thread wakeup pair — `eventfd` on Linux, `AF_UNIX` `socketpair` on macOS, verified loopback TCP socketpair on Windows — packing `(read_fd << 32) | write_fd`, or `-1` on error/Wasm32;
  wrapped as `Send` `WakeHandle` in `std/net`)
- `int32_t pion_poll_wakeup_signal(void *w, int32_t write_fd);` (`poll_wakeup_signal(w, write_fd : Int) -> Bool`;
  thread-safe non-blocking signal;
  `EAGAIN` counts as `true` since a wakeup is already pending;
  returns `false` on Wasm32)
- `int32_t pion_poll_wakeup_drain(void *w, int32_t read_fd);` (`poll_wakeup_drain(w, read_fd : Int) -> Int`; drains pending wakeups, returning `> 0` if woken, `0` if empty, `-1` on error/Wasm32)
- `void    pion_poll_wakeup_close(void *w, int32_t read_fd, int32_t write_fd);` (`poll_wakeup_close(w, read_fd : Int, write_fd : Int) -> Unit`; no-op on Wasm32)
- `int32_t pion_net_last_errno(void *w);` (`net_last_errno(w) -> Int`; calling thread's raw OS socket/poll error: `errno` on POSIX, `WSAGetLastError()` on Windows, `0` on Wasm32)

### 4.3 Profiler Runtime (`runtime/pion_prof.h`, `runtime/pion_prof.c` → `libpionrt_prof.a`)

The profiler is a **separate runtime archive**: `libpionrt_prof.a` = `pion_rt.c` compiled with `-DPION_PROF=1 -fno-omit-frame-pointer` + `pion_prof.c` + `pion_math.c` (member `pion_math_prof.o`) (and `libpionrt_cli_prof.a` for `pionc` itself). Every hook in `pion_rt.c` sits under `#ifdef PION_PROF`, so the default `libpionrt.a` gains **0 bytes** and default `pionc build|run|test` output is bit-for-bit unchanged.
Bootstrap/gate scripts prebuild `out/libpionrt_prof.a` and `out/libpionrt_cli_prof.a`;
`scripts/build-prof-rt.sh` is the one definition of their flags for `scripts/build-release.sh` and `scripts/install.sh`.
Every non-Windows release package carries `lib/libpionrt_prof.a` (`scripts/package-release.sh` fails without it).
Windows packages do not yet (a known difference): they carry `share/pion/runtime/pion_prof.c` and its headers, and `--profile` builds the archive on demand, which needs a C compiler on the machine.

- **Mode bitmask `prof_mask`** (shared by Native, Wasm32, CAS keys and the CLI): `PION_PROF_NONE = 0`, `PION_PROF_CPU = 1`, `PION_PROF_ALLOC = 2`, `PION_PROF_RC = 4`, `PION_PROF_ALL = 7`. `uint32_t pion_prof_build_modes` (default `PION_PROF_ALL`) records the compiled capabilities;
  a binary built with inline RC cannot see every RC operation (`rc_partial`, §5.9).
- **Public API**: `void pion_prof_anchor(void)` (address anchor for load-slide computation), `pion_prof_init`, `pion_prof_flush`, `pion_prof_pause`, `pion_prof_resume`, `pion_prof_reset`, `pion_prof_thread_init`. Internal hooks (`pion_prof_on_alloc`, `pion_prof_on_retire`, `pion_prof_on_backing_alloc|free|realloc`, `pion_prof_on_reserved_add|sub`, `pion_prof_on_rc_inc|dec|destroy|freeze`) are called only from `pion_rt.c`. The raw profile is flushed at `atexit` and right before `abort()` in a panic.
- **Live snapshots** (Native POSIX): `int pion_prof_snapshot(const char *path)` writes a cumulative `PIONPROF 1` report without ending the current window or changing sampling, counters or the final flush.
  A nonempty path is atomically replaced without rotation.
  With `NULL` or an empty path, the previous `<PION_PROF_OUT>.snap` moves to `.snap.prev` on a best-effort basis before the new `.snap` is published.
  The call returns `0` on success and `-1` on error, reentry, disabled profiling, after a terminal flush or on Windows.
  Retained mode holds managed allocation and retirement hooks during the write so live objects and their stacks agree.
- **Environment** (read once by `pion_prof_init`, then `unsetenv`'d unless `PION_PROF_INHERIT=1`, so child processes never clobber the parent's output):
  - `PION_PROF_OUT=<path>` — enables profiling; raw profile written via temp file + atomic rename.
    On native POSIX targets, `%p` expands to the current process ID in decimal and `%%` to a literal `%` in both final and default snapshot paths.
    Other percent sequences and a trailing `%` are preserved.
  - `PION_PROF_SNAPSHOT_SEC=<N>` (Native POSIX) — with `PION_PROF_OUT`, a background thread calls `pion_prof_snapshot(NULL)` every `N` seconds until flush, including across window resets.
    Positive decimal integers are capped at 86400 seconds.
    Missing, zero or invalid values disable periodic snapshots.
    Compare consecutive reports with `pionc profile diff <out>.snap.prev <out>.snap`.
  - `PION_PROF_MODES=<0..7>` — requested modes (`0` disables all sampling and hooks, leaving the window clocks and hardware counters: `--profile=counters`, §5.9;
    Native default `3` = `cpu,alloc`;
    `pionc` always sets it explicitly).
  - `PION_PROF_HZ=<10..10000>` — `ITIMER_PROF` frequency (default `997`). The kernel checks `ITIMER_PROF` only on its scheduler tick, so the period really delivered can be longer (4 ms at Linux `CONFIG_HZ=250`);
    the report's `observed_cpu_interval_us` shows it.
  - `PION_PROF_SAMPLE_RATE=<N>` (`N >= 1`) — deterministic 1-in-N **stack** sampling for alloc/RC events (default `1` on Native, `64` on Wasm32). Per-type-tag and per-domain totals are always exact regardless of `N`.
  - `PION_PROF_RETAINED=0|1|sampled` — track live objects for exact `inuse` stacks and peak-live attribution (default `0`).
    `sampled` tracks only the live objects whose alloc stack was sampled (1 in `PION_PROF_SAMPLE_RATE`), so `STACK inuse` lines count about `1/N` of the live objects and never carry the unsampled `0x0` stack, while `TAG` / `TYPE` totals stay exact;
    the report still says `retained=1`.
  - `PION_PROF_MAX_STACKS=<N>` (Native) — most distinct alloc / RC / backing stacks kept (default `262144`, clamped to `1024..1048576`, invalid values use the default);
    the table grows on demand, and events past the limit count in `dropped_alloc` / `dropped_rc`.
    Before a stack is looked up, blocks of 1 to 4 frames repeated back to back (recursion, direct or mutual) are folded to one copy, so a recursion takes one stack whatever its depth.
  - `PION_PROF_INHERIT=0|1` — keep the variables for child processes (default `0`).
- **CPU sampling walks frame-pointer stacks on Native (`cpu_stack_mode: "full"`)**: the `SIGPROF` handler reads the interrupted PC (arm64 PAC stripped) into a static lock-free 65,536-slot open-addressing PC table (self time;
  linear probe ≤ 32, overflow counted in `dropped_cpu`) and walks the interrupted frame-pointer chain (≤ 128 frames, return addresses PAC stripped, `- 1`) into a static lock-free 8,192-slot stack table whose frames are bump-allocated from a static 524,288-frame pool (`STACK cpu 0 <count> 0 <frames>`, `frames[0]` = the PC;
  both are zero-filled BSS, resident only as far as samples touch them). It never allocates or locks.
  A deeper stack keeps its innermost 128 frames and is counted in `truncated_cpu` (alloc/RC/backing stacks likewise keep 128 frames and count in `truncated_alloc` / `truncated_rc`). `pion_prof_pause` / `pion_prof_resume` only gate recording: the `ITIMER_PROF` timer keeps running across them (re-arming it restarts the period,
  which left windows shorter than one kernel tick unsampled). The walk reads only aligned, strictly ascending frame records inside `[sp, stack top)` of the interrupted thread,
  which is always mapped: threads that ran `pion_prof_thread_init` publish their stack bounds into a fixed 128-slot lock-free atomic sequence table (`g_thread_stacks`,
  retired on thread exit via a `pthread_key_t` destructor), so the `SIGPROF` handler looks up `[lo, hi)` by `sp` without touching TLS or calling `pthread_*` on either Linux or macOS (an unregistered/foreign thread or table overflow yields only `frames[0]`,
  and Apple `arm64e` strips PAC from observed frame pointers via `ptrauth_strip` before range validation). Every function on a stack gets that stack's samples once (recursion is not double counted) as `cum_cpu_pct`. A sample in a frameless function or in a prologue keeps that function's own PC (`frames[0]`), but the walk skips its immediate caller and goes on at the caller's caller;
  a function that left through a tail jump is no longer on the stack, so neither the samples of what it jumped to nor the allocations made after the jump count to it (QBE omits the frame record only as described above: an x86-64 leaf, or a function without stack slots or callee-saved registers whose every call is a tail call;
  `libpionrt_prof.a` is built with `-fno-omit-frame-pointer`). When the stack table or its frame pool overflows, `cpu_stack_mode` reports `"pc_only"` and `cum_cpu_pct` is `null` (cumulative times would be incomplete), as it is when CPU sampling is off.
  Wasm32 CPU profiles come from `node --cpu-prof` and carry full stacks (`cpu_stack_mode: "full"`).
- **Exact accounting domains** (non-overlapping): `managed` (RC objects: one alloc hook on successful allocation, one retire hook in `pion_destroy` after `drop` and before the slot is reused), `backing` (raw buffers: slab raw alloc/free and the `realloc` branches of array/string-builder growth, attributed by synchronous caller frame such as `pion_arr_grow`, `pion_map_grow`, `pion_strbuf_grow`;
  read-only `mmap` `Bytes` excluded), `reserved` (OS memory held by the allocator: slab chunks, medium cache, large objects → `reserved_bytes` / `peak_reserved_bytes`), and `rc` (`rc_inc`, `rc_dec`, `rc_atomic_inc`, `rc_atomic_dec`, `rc_destroy`, `rc_immortal` per type tag). Alloc/RC stacks are captured synchronously (outside signal context) by a frame-pointer walk validated against the thread's real stack bounds;
  unknown bounds yield an empty stack, never a guessed one.
- **Wasm32**: `runtime/pion_wasm_rt.mjs` enables alloc/RC/retained profiling only when `PION_PROF_OUT` is set (zero overhead otherwise), maps `wasm-function[N]` frames through the module's `name` section, and writes the same `PIONPROF 1` raw format (§5.9). The compiler side is `emit_wasm_from_ssa_units_prof(units, emit_names, prof_mask, on_stage)` (`prof_mask = 0` is identical to `emit_wasm_from_ssa_units_opts`): any non-zero mask forces the `name` section;
  `PROF_ALLOC` routes every allocating/freeing helper through `pion_rt.*` imports instead of in-module fast paths;
  `PROF_RC` does the same for `pion_rc_inc` / `pion_rc_dec`. `PION_WASM_RT_ABI` is `4`.

### 4.4 Wasm32 Plugin ABI (`--wasm-plugin`, `--wasm-trap-panic`, `#wasm_import`)

Pion's linear-memory `wasm32` target supports standalone, zero-JS-glue plugins that run identically in browsers, desktop runtimes, servers, and non-JIT mobile/iOS interpreters (e.g. `wasmi`, Wasmtime, V8, JavaScriptCore) with no `pion_wasm_rt*.mjs` host dependency:

- **`--wasm-trap-panic`** (`--target wasm32` only;
  `WASM_FLAG_TRAP_PANIC = 1`): lowers `pion_panic`, `pion_panic_oob`, `pion_debug_assert` (`if cond == 0 { unreachable }`), and invalid `Bytes::new` slow-path traps into in-module Wasm `unreachable` traps instead of importing `pion_rt.pion_panic*` / `pion_rt.pion_debug_assert` / `pion_rt.pion_bytes_new` (respecting user `extern "C"` definitions and explicit `#wasm_import` bindings;
  under `--profile=alloc`, `pion_bytes_new` remains routed through the profiled host allocator).
- **`--wasm-plugin`** (`--target wasm32` only, mutually exclusive with `--entry-symbol`; implies `--no-main` + `WASM_FLAG_TRAP_PANIC | WASM_FLAG_PLUGIN_ABI`):
  - Suppresses `main` wrapper emission (`--no-main`) so only user `extern "C" fn` definitions with bodies and the canonical Plugin ABI exports are exported.
  - Exports two canonical memory-management functions backed by Pion's unified pure-Wasm slab/large allocator (or explicit `#wasm_import` / internal `pion_ptr_alloc`/`pion_ptr_free` bindings if declared, user exported `extern "C"` overrides matching the exact canonical `(i32) -> i32` / `(i32) -> ()` signatures if defined, or profiled host `pion_ptr_alloc`/`pion_ptr_free` when `--profile=alloc` is active) so hosts never inspect internal `__pion_slab_ctl` layout:
    - `pion_plugin_alloc(size: i32) -> i32`: returns `0` for `size <= 0`;
      otherwise returns an 8-byte-aligned zero-initialized linear-memory pointer usable interchangeably with `ptr_alloc`/`ptr_free`/`bytes_from_ptr`/`bytes_copy_to_ptr`/`cstr_to_str`, trapping (`unreachable`) on OOM (`memory.grow == -1`) or size overflow (`> 0x7FFFFFE8`).
    - `pion_plugin_free(ptr: i32) -> ()`: no-op on `ptr == 0`; otherwise returns the buffer to the unified allocator.
  - Emits Section 8 (`start`, `__pion_wasm_start`) so `__pion_slab_ctl` and any packed static string table are self-initialized automatically at module instantiation time before any exported `extern "C" fn` or `pion_plugin_alloc` runs.
- **`#wasm_import("mod")` / `#wasm_import("mod", "name")`**:
  - Allowed only on non-bodied, non-variadic `extern "C" fn` declarations (whose link name follows the general `extern "C"` unquoted QBE link symbol rule `[A-Za-z._][A-Za-z0-9_.$]*`);
    specifies the exact non-empty valid UTF-8 Wasm Section 2 `(import "<mod>" "<name>" ...)` namespace and field name (defaulting `<name>` to the declaration's C symbol when omitted;
    arbitrary Wasm names such as hyphens go in `#wasm_import("mod", "name")`), persisted in `.pionsig` / `.pionstub` across packages, and checked for conflicting target or Wasm ABI signature bindings on the same C symbol (`E_WASM_IMPORT_CONFLICT`).
  - Explicit `#wasm_import` bindings take precedence over built-in `pion_rt` lowering, native float math lowering, Wave P2 pure-Wasm runtime templates, and `--wasm-trap-panic`, and work for both direct calls and address-taken `c_fn_ptr(...)` indirect calls.
  - On native targets, `#wasm_import` is a no-op (0-byte QBE SSA difference; normal C symbol linking applies).
  - Section 2 emits `pion_rt.__pion_rt_abi_v6` **only** when at least one remaining import belongs to the `"pion_rt"` module.
    A plugin that uses only pure-Pion containers/strings/bytes/map/sync/SHA-256/SIMD plus optional `#wasm_import("host", ...)` host functions has **zero `pion_rt.*` imports**.
- **Initialization, OOM, and Trap Re-Entry Contract**:
  - Linear memory (`memory`) is always exported. Module instantiation executes Section 8 (`start`) once to initialize the allocator control block and unpack static strings.
  - Every exported `extern "C" fn` that may observe module-level constants (any body containing a constant reference, user/extern/indirect/callback/custom-`Eq` call, or function/closure value) lazily invokes its package/dependency `init_consts` once via an idempotent guard before executing its body;
    purely self-contained constant-free exports (such as `abi_version() -> Int { 1 }`) omit the `init_consts` prologue for zero startup overhead (hosts requiring eager initialization may export and call `--init-symbol`). If a top-level constant initializer traps mid-initialization, the instance is considered poisoned and the host MUST discard and re-instantiate it.
  - After instantiation and const initialization, Wasm32 panic/OOB/division/OOM traps preserve RC barriers (`SPEC.md §1`, `cleanup_wasm32_rc_ssa_opts` bit `8`) and leave the allocator metadata consistent on `memory.grow == -1` OOM, though any in-flight call's temporary RC objects are leaked on trap;
    hosts seeking strict memory isolation across untrusted traps should re-instantiate the module.

---

## 5. Agent JSON Protocols

- **Command help**: `pionc <command> --help` (or `-h`) prints the command's usage to stdout and exits 0 without running the command, loading the project or touching its caches.
  With `--json` before or after the help flag, stdout is `{"ok":true,"usage":"..."}` with the same text.
  A kind or subcommand goes first, as in `pionc query types -h` and `pionc cache key --help --json`.
  An unknown command or kind is an error.
  Option values, search terms after `search --` and program arguments after a `run` input, evaluation or `--` retain their meaning.
- **Coded driver errors**: a driver error whose message starts with a stable code (`E_XXX: ...`, e.g. `E_STD_NOT_FOUND`, `E_PROFILE_STRIPPED`) is printed as `{"ok":false,"code":"E_XXX","error":"..."}` (the message without the prefix) under `--json` and as `error[E_XXX]: ...` on stderr otherwise, by every command that reports it (`check`, `lint`, `test`, `doc`, `bench`, `add`, `build`, `run`, `fetch`, ...).
- **Source path inputs**: `.pionstub` and `.pionsig` are compiler-internal CAS artefacts (§6);
  their file suffix unlocks stub-only behaviour (`from_stub`, the `// @pion-feff` / `// @pion-mut-global` / `// @pion-pure` / `// @pion-no-runtime-init` header lines), so they are never accepted as user source.
  Every path argument of `check`, `lint`, `query`, `emit-sig`, `build`, `run`, `fmt`, `test`, `doc`, `bench` and `extract-lean` ending in `.pionstub` or `.pionsig` (ASCII case-insensitively, ignoring trailing `/`, `\`, `.` and spaces) fails with `E_INTERNAL_ARTIFACT_INPUT` (exit `1`;
  `{"ok":false,"code":"E_INTERNAL_ARTIFACT_INPUT","error":"..."}` under `--json`, `error[E_INTERNAL_ARTIFACT_INPUT]: ...` otherwise) before anything is read, parsed or type-checked;
  program arguments after the `run` target are not paths and are not checked.
  Directory and package loading only ever collects `*.pion` files (case-sensitively), so a stray `.pionstub` / `.pionsig` inside a package is ignored.
  `check --server` overlay paths must end with `.pion` (§5.7).

### 5.1 `pionc check --json <path>`
```json
{
  "ok": false,
  "diagnostics": [
    {
      "file": "src/app.pion",
      "line": 12,
      "col": 5,
      "code": "E_NOT_SEND",
      "message": "cannot capture mutable non-Send value `counter` inside `spawn`",
      "expected": "Send",
      "found": "MutBox",
      "fixit": "wrap `counter` in `Mutex::new(...)` or `AtomicInt::new(...)`"
    }
  ]
}
```
- `warnings` (optional, present only when non-empty, never affecting `ok` or the exit code): package-graph warnings (§6), first every `W_STD_DUPLICATE` object `{"code","package","dir","message","fixit"}`, then every `W_DUPLICATE_PACKAGE` object `{"code","package","sources","paths","message","fixit"}`;
  with several targets (separate package graphs) all `W_STD_DUPLICATE` objects of every graph come first (target-group order, then package order), then all `W_DUPLICATE_PACKAGE` objects (target-group order, then byte order of the name).
  `pionc lint` and `pionc check --server` (§5.7) report the same field.
- `--workspace`: on a `[workspace]` root or any member subdirectory (elevated to the enclosing workspace root), overrides `[workspace].default-members` (§6) to check all `[workspace].members`.
  It is mutually exclusive with `--package` / `-p`, compatible with `--exclude`, rejected by `--server`, and fails closed on standalone packages without an enclosing `[workspace]` or bare file targets (`--workspace needs a pion.toml workspace`).
- `--include-tests`: the `*_test.pion` files are checked too, as `pionc test` (without `--no-deps`) compiles them: those of every selected local package (`--package` / `--exclude` select, without filters every package but git and standard library ones and those reached only through a `[dev-dependencies]` edge), seeing the package's `[dev-dependencies]` (loaded as `pionc test` loads them;
  still importable from test files only), and of each directory target without `pion.toml`.
  A package's test files are checked after its production files and its test closure (`[dev-dependencies]` and their production closures) check clean, so a production error is reported once, without the tests behind it.
  The production diagnostics, keys and order are those of a plain `check`; the test files' diagnostics follow their package's.
  `--fix` takes it too and then applies edits in test files.
- `unchecked_test_files` (optional, present only when non-zero, never affecting `ok` or the exit code): without `--include-tests`, how many `*_test.pion` files those packages and directories have that this run did not check;
  without `--json` a `note:` line on stderr says the same.
- `E_PARSE` noise control: parser `E_PARSE` diagnostics at a `(line, col)` already reported by the lexer (or exact duplicate `(line, col, message)` parser diagnostics) are deduplicated;
  downstream type-checker diagnostics whose line falls inside the enclosing top-level declaration range of an `E_PARSE` error are suppressed while unaffected sibling declarations, clean sibling files, and recoverable `E_HABIT_*` diagnostics continue to report normally.
- `edits` (optional, emitted only when non-empty): source patches `[{"file","line","col","end_line","end_col","replacement","applicability"}]` replacing the 1-based range `[line:col, end_line:end_col)` (end exclusive, columns in bytes;
  an empty range is an insertion). `applicability` is `"machine"` (deterministic, safe to apply blindly without placeholders or follow-up edits) or `"maybe"` (inserts placeholders such as `panic("todo")`/`0`, wraps a binding in `Mutex::new(...)`, or requires follow-up edits at other sites).
  `pionc check --fix` and `pionc lint --fix` apply only `"machine"` edits. Edits of one diagnostic never overlap: apply them from the last offset to the first.
  Each distinct edit is attached once.
  All 12 agent error classes of `benchmarks/agent_eval` carry one:
  - `E_TYPE_MISMATCH` (return type, `"machine"`) — a function body whose type contradicts the declared return type: rewrites the declared return type to the body's type.
  - `E_TYPE_MISMATCH` (arity, `"maybe"`) — too many arguments: deletes the extra ones; too few: appends a type-default placeholder for each missing parameter (`0`, `""`, `false`, ...).
  - `E_TYPE_MISMATCH` (unknown field, `"machine"`) — replaces a misspelt field with the closest declared field when it is unique and within Levenshtein distance 2.
  - `E_NON_EXHAUSTIVE` (`"maybe"`) — inserts the missing `match` arms (`panic`-bodied) before the first arm.
  - `E_PRIVATE_SYMBOL` (`"machine"`) — inserts `pub ` at the target declaration.
  - `E_TRAIT_NOT_IMPLEMENTED` (`"maybe"`) — appends an `impl Trait for Type { ... }` skeleton (every trait method with its signature, `panic("todo")` bodies) after the type's declaration (generic bounds and `dyn Trait` conversions).
  - `E_TRAIT_METHOD_SIGNATURE` (`"machine"`) — rewrites the impl method's return type to the trait's.
  - `E_NOT_SEND` (bare non-`Send` mutex lock, `"machine"`) — `check --fix` can replace an isolated `let v = m.lock()` and the matching `m.unlock()` in the same block with `m.with_lock(fn(v) { ... })`, or `m.unlock(value)` with `m.update(fn(v) { ...; value })`.
    The nonempty body stays in place, including its comments.
    A discarded non-`Unit` tail gets an explicit `()`.
    Only `unlock()` can carry one simple, concrete `Send` binding out as the result of `with_lock`.
    Its outer binding has `mut` only for subsequent writes.
    If those are the only writes, a third edit removes the original inner `mut`.
    The edits require a stable identifier or field path, canonical single-line boundaries, no other bare lock operations in the region, no control flow out of the callback and no use of the guard after release.
    Files with parse errors or other machine edits are skipped.
    A write-back through `unlock(value)` or a nested `update` must not transfer a non-`Send` payload from another lock.
    A package recheck must leave the expected number of unmatched lock errors per file and preserve all other diagnostics by code, message and multiplicity across the entire package, including diagnostics without a file.
    If a preview fails only in edited files, the checker restores those files and rechecks the remaining edits together once.
    Any change in an unedited file or a package-level diagnostic, or any failure on the second check, cancels the batch.
    Ambiguous captures, escapes, layouts or typing keep just the fix-it.
    Nested pairs can be fixed inside out on successive rounds.
  - `E_NOT_SEND` (`"maybe"`) — a captured non-`Send` local: wraps its declaration in `Mutex::new(...)` (and its type annotation in `Mutex[...]`), or prefixes the capture with `move` where ownership transfer fits.
    Uses of the binding inside the closure are left as they are and may need a second step (e.g. `with_lock`).
  - `E_UNHANDLED_RESULT` (`"machine"`) — prefixes the discarded statement with `let _ = `.
  - `E_CAPABILITY_MISSING` (`"maybe"`) — inserts `world : World` as the first parameter of the enclosing function; its call sites then report the arity and need a second step passing `world`.
  - `E_NO_IO_VIOLATION` — emitted (with no `edits`) when a `#no_io` / `#render_thread` function, `impl` method, or nested closure accepts/references `World` or calls any `World`-gated IO builtin, runtime primitive, `scope`, or library-mode filesystem IO primitive (`fs_mmap_ro`, `fs_write_atomic_bytes`).
  - `E_GUARD_ELSE_NOT_DIVERGE` — emitted (with advisory `fixit`, no semantic-changing `edits`) when a `guard ... else { ... }` block can fall through without diverging.
  - `E_CONST_CYCLE` — emitted when top-level `let` initializers in a package form a dependency cycle (directly or through same-package direct function calls), reporting the full cycle path.
  - `E_MISSING_TYPE` (`"machine"`) — inserts the inferred return type (`-> T`) (no edit for an uninferable empty `let` collection: the fix-it names the annotation to add).
  - `E_TYPE_MISMATCH` "cannot assign to immutable variable" (`"machine"`) — `let x` → `let mut x` at the declaration (also for an immutable root passed as `mut <place>`);
    a plain identifier passed to a `mut` parameter gets a `mut ` insertion (`"machine"`).
  - `E_VERIFY_UNSUPPORTED`, `E_VERIFY_MOVE`, `E_VERIFY_BORROW_ESCAPE`, `E_VERIFY_MUT_ESCAPE`, `E_VERIFY_ALIASING`, `E_VERIFY_CLOSURE_CAPTURE`, `E_VERIFY_UNVERIFIED_CALLEE` — `mut` / `#verify` rules of §3.4 (fix-its, no `edits`).
  - `E_BENCH_LOOP_CONTEXT`, `E_BENCH_LOOP_DUPLICATE`, `E_BENCH_LOOP_CONTROL_FLOW` — `bench` / `bench_loop` rules of §3.2 (fix-its, no `edits`).
  - `E_TEST_PARAMS` (`"maybe"`) — a `test` / `bench` parameter list other than one `World` parameter (§3.2); the edit rewrites the list to `(<name> : World) `.
  - `E_DERIVE_UNKNOWN` — an unknown `#derive` name: `"maybe"` writing the derive name another most likely means (§3.2 **Attributes fail closed**);
    other `E_DERIVE_UNKNOWN` diagnostics, a name to remove (`Clone` / `Copy` / `Debug`, a derive the list already has) included, carry a fix-it and no `edits`.
  - `E_DERIVE_NO_PROVIDER` — the edit inserts the providing package's `import` (§3.2 **Derives**;
    `"machine"` when one dependency provides it, `"maybe"` when the standard library's package still needs its `pion.toml` line).
  - `E_DERIVE_AMBIGUOUS_PROVIDER`, `E_DERIVE_ATTR`, `E_DERIVE_UNSUPPORTED` — `#derive(...)` / `#json(...)` rules of §3.2 **Derives** (fix-its, no `edits`).
  - Cross-language agent habit diagnostics (zero false positives on valid Pion, Pion-JSX, `<`/`>` comparisons, bitwise `&`, `match` `=>`, and supported `#[...]` attributes):
    - `E_HABIT_ANGLE_GENERICS` — `<T>` generics in `fn`/`struct`/`enum` type parameter lists or type arguments (`Vec<Int>`, `Option<Int>`);
      attaches `"machine"` edits replacing `<...>` with `[...]` on clear single-line forms.
    - `E_HABIT_RUST_REF` — Rust-style `&mut x` (`"machine"` edit → `mut x`), `&x` (`"maybe"` edit → `x`), or `&T`/`&mut T` in type position.
    - `E_HABIT_RUST_ATTR` — unsupported Rust-style `#[...]` attributes (while keeping `#derive(Eq)`/`#[derive(...)]`, `#no_io`/`#[no_io]`, `#render_thread`/`#[render_thread]`, `#any_thread`/`#[any_thread]`, `#verify`/`#[verify]`/`#![verify]`, `#verify_opaque`/`#[verify_opaque]`, `#thread_local`/`#[thread_local]`, and the file-level `#![no_io]`/`#![render_thread]`).
    - `E_HABIT_JS_CONST` — `const x = ...` at top level or statement position (`"machine"` edit `const` → `let`).
    - `E_HABIT_JS_FUNCTION` — `function foo(...)` or `function(...) { ... }` (`"machine"` edit `function` → `fn`).
    - `E_HABIT_STRICT_EQ` — `===` / `!==` (`"machine"` edit → `==` / `!=`).
    - `E_HABIT_ARROW_FN` — `(...) => { ... }` / `(...) => expr` / `x => { ... }` outside `match` and JSX (`"machine"` edits on `(...) => { ... }`).
    - `E_HABIT_MOONBIT_PKG` — MoonBit `@pkg.name` (`"machine"` edit → `pkg::name`).
  - See `docs/diagnostics.md` for executable `before`/`after` examples of every core and `E_HABIT_*` diagnostic code (automatically verified by `compiler/src/core/diagnostics_doc_test.pion`).

### 5.2 `pionc query <kind> --json <path>`
- `--package <name>` belongs to `query types` only, and `--include-tests` belongs to `query types` and `query analyze` only: every other kind refuses them (exit `1`, `{"ok":false,"error":"..."}` under `--json`) rather than ignoring them.
- `defs`: `{"defs":[{"pkg":"...","name":"...","kind":"fn|struct|enum","pub":true,"file":"...","line":10,"sig":"..."}]}`
- `sig`: compact `.pionsig` export table in JSON
- `callers`: `{"callers":[{"fn":"...","calls":["..."]}]}` (workspace targets add `"pkg"` to every entry)
- `deps`: `{"packages":[{"name":"...","deps":["..."],"sig_hash":"..."}]}`
- `analyze`: `pionc query analyze [--include-tests] [--target <t>] [--locked] [--offline] [--json] <path>` — runs the real `TypeChecker` (in analysis mode, zero overhead on normal `check`/`build`) and exports a typed call graph, struct/enum mutability metadata, closure capture/call records, `extern` declarations, `test`/`bench` blocks, and top-level `let`/`#thread_local` initializers in deterministic declaration order for external static auditors (such as `invar audit`):
  ```json
  {
    "ok": true,
    "types": [
      {"pkg":"app","name":"State","kind":"struct","is_val":false,"has_mut_fields":true,"file":"src/main.pion","line":3}
    ],
    "fns": [
      {"pkg":"app","name":"build_view","file":"src/main.pion","line":10,"no_io":true,"calls":[{"target":"signals::Signal::set","line":14,"col":5}]}
    ],
    "closures": [
      {
        "pkg":"app","enclosing_fn":"app::build_view","file":"src/main.pion","line":18,"col":22,
        "context_callee":"view::Live::By","context_arg":"0",
        "captures":[{"name":"count","is_mut":true,"ty":"Int","is_val_struct":false,"has_mut_fields":false,"is_mutable_ty":false,"decl_line":11}],
        "calls":[{"target":"signals::Signal::get","line":18,"col":30}],
        "capture_uses":[{"name":"count","methods":[],"field_gets":[],"escaped":true}]
      }
    ],
    "externs": [
      {"pkg":"app","name":"c_get","abi":"C","c_symbol":"getenv","wasm_import_mod":"","wasm_import_name":"","has_body":false,"is_pub":false,"no_io":false,"file":"src/main.pion","line":1}
    ],
    "tests": [
      {"pkg":"app","name":"smoke","kind":"test","has_world":true,"no_io":false,"file":"src/main_test.pion","line":1,"calls":[{"target":"std/os::env_get","line":2,"col":11}]}
    ],
    "consts": [
      {"pkg":"app","name":"DEFAULT_ENV","is_pub":false,"is_thread_local":false,"no_io":false,"file":"src/main.pion","line":2,"calls":[{"target":"app::c_get","line":2,"col":20}]}
    ]
  }
  ```
  - Inputs: a single `pion.toml` package or workspace root, or one or more manifestless `.pion` files or directories analyzed as one package.
    A single manifestless directory with `src/` reads its root and `src/` files;
    several manifestless directories read their own files only, not `src/`.
    Several inputs of which any holds a `pion.toml` are refused (exit `1`, `{"ok":false,"error":"..."}` under `--json`) rather than merged across manifests;
    so is an input that fails to load (for example a `path` dependency whose directory is missing).
  - Each workspace package is type-checked against exactly its own production closure (its `[dependencies]` and theirs), never against a package it does not depend on or itself, as `pionc check` does.
  - With `--include-tests`, every input follows the isolation of `pionc check --include-tests`: production files are checked first, without `*_test.pion` or `[dev-dependencies]`.
    A local workspace package whose production check passed, and whose test closure (its production closure plus its `[dev-dependencies]` and their production closures) did, and that has `*_test.pion` files, is then analyzed in its test view (`*_test.pion` appended, `[dev-dependencies]` importable from `*_test.pion` only, dev-dependency aliases resolved to canonical package names in `calls[].target`), whose records replace its production ones.
    Manifestless inputs (a package directory with or without `src/`, several directories, or files) do the same with the `*_test.pion` files of each directory input.
    A package whose production check fails keeps its production records and diagnostics, and its test files are not analyzed.
  - `externs` lists every `extern` declaration (both bodyless imports and bodied exports, including `#wasm_import` module/name metadata);
    `tests` lists every `test` (`"kind":"test"`) and `bench` (`"kind":"bench"`) block with `has_world` and direct `calls` (closures inside `bench` blocks carry `"enclosing_fn":"<pkg>::bench::<name>"`, and inside `test` blocks `"<pkg>::test::<name>"`);
    `consts` lists every top-level `let` and `#thread_local let` with its initializer `calls`.
  - `has_mut_fields` is true when a `struct`/`enum` directly or transitively contains a `mut` field or mutable container (`Array`, `FixedArray`, `Map`, `Bytes`, `StringBuilder`), with cycle protection for self-referential types.
  - `captures` lists outer lexical variables referenced inside a closure (penetrating nested blocks and nested closures);
    `calls` on a function or closure records only direct canonical calls (`pkg::fn`, `pkg::Type::method`, `Trait::Type::method`, `pkg::Enum::Variant`, `builtin::...`, `closure::name`) without mixing nested closure calls into outer scopes.
  - `capture_uses` aligns 1:1 in order with `captures` and summarizes syntactic AST-level lexical uses of each captured variable across the closure body (respecting lexical shadowing by parameters, `let`/`let`-tuple, `if`/`while`/`guard`/`&&` `is`-pattern bindings, `match` arms, loop variables, blocks, and nested closures): `name` is the captured variable name, `methods` is the sorted deduplicated list of names syntactically called directly as `cap.name(...)` (including callable fields;
    no semantic callee resolution is performed, so downstream auditors validate against per-type allowlists), `field_gets` is the sorted deduplicated list of field names syntactically read via zero-argument `cap.field.get()`, and `escaped` is `true` if `cap` appears unshadowed in any other expression position (including call arguments such as `cap.method(cap)`, standalone field reads, non-zero-arg `.get(...)` or `.set(...)`, struct literal field values, string interpolation `\{cap}`, or any unshadowed reference inside a nested closure, which marks the outer closure's `escaped: true` without mixing into the outer closure's `methods` or `field_gets` while the nested closure records its own `capture_uses` independently).
  - `context_callee` and `context_arg` (named argument label such as `"text_by"`/`"children"`, or positional index `"0"`, else `""`) record when a closure is passed directly to a function, method, variant constructor, or Pion-JSX component call.
  - When parse or type diagnostics exist, `"ok": false` and `"diagnostics": [...]` are included alongside any partial analysis results collected (exit code `1`; exit code `0` when `"ok": true`).
- `types`: `pionc query types [--json] [--include-tests] [--target <t>] [--locked] [--offline] [--package <name>] <target>` — runs the real `TypeChecker` in opt-in type-recording mode (zero overhead on normal `check`/`build`,
  zero side effects on type inference or diagnostics) and outputs exact UTF-8 byte-span expression types (`expr_tys` with `start_byte`, `end_byte`, optional `op_byte`/`role`/`receiver_ty`/`ty_canon`,
  and order-independent `ambiguous` + sorted `candidates` on shared or-pattern bodies), resolved call sites (`call_targets` classified into `pkg_fn` / `pkg_method` / `trait_method` / `builtin` / `ctor` / `closure_local` / `closure_param` / `closure_field` / `indirect` / `unresolved` / `ambiguous`),
  and binding types (`bindings` with exact identifier byte spans for `let`/`let_tuple`/`const`/`param`/`closure_param`/`for_range`/`for_in`/`for_in_idx`/`pattern`):
  ```json
  {
    "ok": true,
    "diagnostics": [],
    "files": [
      {
        "file": "src/main.pion",
        "expr_tys": [{"start_byte": 12, "end_byte": 20, "ty": "Int"}],
        "call_targets": [{"start_byte": 12, "end_byte": 20, "op_byte": 15, "kind": "pkg_fn", "target": "app::add", "param_tys": ["Int", "Int"], "ret_ty": "Int"}],
        "bindings": [{"name": "x", "kind": "let", "start_byte": 4, "end_byte": 5, "ty": "Int"}]
      }
    ]
  }
  ```
  - Exits `0` iff `diagnostics` is empty, else `1` while still emitting best-effort JSON. Virtual workspaces require `--package <name>`.
- `<path>` may be a file, a package directory (its `src/` included) or a `pion.toml` workspace root: `defs`/`sig`/`callers`/`analyze` then cover every package in one call.

### 5.3 `pionc test [--release|--dev] [--json] [--timings] [--target <t>] [--workspace] [--package <name>|-p <name>]... [--exclude <name>]... [--deps|--no-deps|--only-pkg] [--filter <substr>]... [--allow-empty] [--jobs <n>] [--isolate] [--events <path>] [--no-run [-o <out>]] [--write-reach <out>] [--affected-from <base> [--explain] [--allow-unverified-baseline]] [path1 ...]`
- Runs all `test "name" { ... }` blocks (active `debug_assert` by default / `--dev`). Passing `--release` (mutually exclusive with `--dev`) compiles both dependency packages and test binaries in release mode — stripping `debug_assert` to 0 bytes (while keeping `panic`,
  `abort`, and explicit test assertions active), applying release QBE IL optimizations and native RC fast-path inlining (`inline_pion_native_rc_ssa_opts`),
  and passing `-Os` (`/O1` for `cl.exe` / `clang-cl`) to `[link] c_sources` unless `cc_flags` already specifies `-O*`/`/O*`. Release dependency `.o` and `cstub_*.o` artifacts use the exact same CAS keys as default native executable `pionc build --release` (same target,
  without custom `--sysroot` or PIC/cdylib flags, so they are zero-copy shared across `build --release` and `test --release`), while `testmeta` (`testsrc_v6`), `testobj_v4`, `testbin`,
  and Wasm32 `testwasm` CAS keys strictly separate dev and `--release` modes so cached dev and release test binaries never collide.
  By default, native tests within a package execute in deterministic interleaved batches (explicit test indices `bin -2 <token> <i0> ... <ik>`): a single batch for `2 <= N <= 16` tests;
  `ceil(N / 16)` batches for `17 <= N <= 1024`;
  `64` batches of 16–128 tests each for `1025 <= N <= 8192`;
  and `ceil(N / 128)` batches of at most 128 tests each for `N > 8192` (test `i` goes to batch `i % num_batches`;
  `bin -2 <token> -1` remains accepted for direct binary invocation), independent of `--jobs` so batch boundaries and `--json` output stay byte-for-byte identical for any `--jobs`. Tests within the same batch share process state.
  For a parallel run with at least 64 batches, the runner may dispatch whole batches longest first using elapsed times from a previous successful run with the same ordered test selection.
  These optional hints live in `$PION_CACHE_DIR/test-schedule/`; missing or invalid history falls back to batch order and never decides which tests execute.
  On the explicit-index token form (`bin -2 <token> <i0> ... <ik>`), the test harness flushes `<token>\n` after every completed test plus one final `<token>\n` upon reaching `@done` (whereas `bin -2 <token> -1` emits only the final `@done` token). If a batch exits non-zero (panic,
  assertion failure, crash, or non-zero exit) or exits `0` early without emitting all `K + 1` tokens (e.g. a test calling `exit(0)` / `_Exit(0)`),
  the runner counts the exact completed prefix `m` (`0 <= m < K`) in `O(1)`: tests `0..m-1` are accepted immediately without re-running (keeping their flushed stdout prefix and discarding any partial stdout from test `m`),
  test `m` alone is queued for Phase 3 isolated replay (`bin <idx>`), and the unexecuted tail `m+1..K-1` resumes in a fresh continuation batch (or directly in Phase 3 when only 1 tail test remains,
  or when a continuation batch fails again at local index `0` to circuit-break all-fail batches straight to parallel Phase 3 isolation);
  unexpected exit anomalies (`m >= K` on non-zero exit, or `exit 127` / `exit -1` spawn/pipe failures with empty stdout) conservatively isolate the whole batch.
  When a test fails or exits `0` early in a shared batch but passes in Phase 3 isolation, `pionc test` prints a `warning:` diagnostic to stderr in deterministic job/test order (naming the test, failure kind / prior-test count, and isolated rerun duration) so shared mutable global state or early exits are surfaced immediately.
  The warning then lists the tests that ran before it in that batch process, in execution order (`; batch prior: [a, b]`; over 16, the first 8, `... (+K more)` and the last 8),
  and what the batch run printed when it failed (`; batch error: <line>`, at most 512 bytes): the last non-empty stderr line of the batch process (a panic's `pion panic at <file>:<line>: <msg>`), else `exit status N` or `killed by signal N (exit status 128+N)`;
  an early `exit(0)` is `exited 0 without returning`, followed by `: <line>` when stderr had one (the bare form is left out of the warning, which already says it).
  The batch process's stderr goes to an unlinked temporary file whose last 4 KiB the runner reads after it exits (stdout stays unbounded on the pipe).
  When at least one such test recovers, the text summary adds `; N isolated rerun` (plural `reruns` for N > 1) and single-package and workspace JSON reports add top-level `isolated_reruns` counting these passes.
  Each recovered test adds `isolated_rerun: true`, `batch_fail` (`failed` or `early_exit`) and, when known, `batch_prior_tests` followed by `batch_prior` (the names of those tests in execution order, complete, so the failing sequence can be replayed) and, when not empty, `batch_error` (the same text as the warning's, at most 512 bytes).
  Tests that did not recover this way carry none of these fields.
  Only with `--timings`, recovered tests also include `isolated_rerun_ms` when the isolated duration is known.
  Passing `--isolate` or setting `PION_TEST_ISOLATE=1` forces strict per-test isolated child processes from the start;
  `--isolate` with `--no-run` (which runs nothing) is refused, like `--deps` with `--no-deps`.
- **Target execution (`--target <t>` / `$PION_TARGET`)**: the real host target is detected from OS / `uname -sm` independently of `$PION_TARGET`. If the active test target equals the host target, tests compile and run natively;
  if the active test target is `wasm32`, tests compile to a Wasm32 test module and execute with the same semantics as `node runtime/pion_wasm_rt.mjs <wasm> <idx>` (one test per fresh `WebAssembly.Instance`: fresh linear memory, globals and data segments, so no state ever crosses tests;
  pass iff `main` returns `0` without throwing or trapping). When more than one test is selected (and neither `--isolate` nor `PION_TEST_ISOLATE=1` is set), `pionc` runs them in batches through the internal `node pion_wasm_rt.mjs --pion-test-batch <token> <wasm> <idx>...` mode, which compiles the module once per process and writes one receipt line `<token>\t<idx>\t<exit code>\t<chunks>` per finished test (`<chunks>`: comma-separated `o<hex>` stdout bytes and `e<hex>` stderr lines in emission order);
  `--jobs N` (default `min(cpu_count, 16)`) runs `min(N, ceil(tests / 64))` interleaved batches (each Node start + module compile serves at least 64 tests;
  `--jobs 1`: one batch) on up to `N` Node processes, using more batches when needed to keep each batch at `<= 256` tests.
  `pionc` then replays each test's output and its `ok`/`FAIL` line strictly in test order, so text and `--json` output are identical for every `--jobs` value and to per-test execution (stdout is replayed only in text mode, stderr in both). A test whose batch process dies before its receipt is re-run alone as `node pion_wasm_rt.mjs <wasm> <idx>`, and the tests after it resume in a new batch process (after two consecutive deaths before any receipt, every remaining test is re-run alone);
  any other cross-platform target (whether requested by `--target` or `$PION_TARGET`) is explicitly refused with a non-zero exit code (and a single JSON document `{"ok":false,"error":"..."}` under `--json`). `pionc check`, `pionc query`, and `pionc doc` also accept `--target <t>` (defaulting to the host target) to evaluate `[targets]` file filters for that target;
  `pionc fmt [--check] [--json] [--jobs <n>]` always formats all `.pion` files regardless of `[targets]`, defaulting to `min(cpu_count, 16)` native worker threads with deterministic input-order reporting.
  Both `pionc fmt` and `pionc fmt --check` preserve CRLF (`\r\n`) when every newline is CRLF, as in a Windows Git checkout with `core.autocrlf=true`.
  Other files use LF (`\n`), so `--check` rejects mixed LF and CRLF endings and `fmt` normalizes them to LF.
  The library function `format_source` always targets LF.
  Formatting is idempotent and preserves decoded `#|` strings, retaining a CR before LF when needed to protect a trailing CR in the payload.
- **Test name filtering**: `--filter <substr>` and `--filter=<substr>` match a case-sensitive literal substring of the test name.
  Repeat either form to select the union in the original order, running each matching test once even when several filters match.
  An empty substring matches every test.
  If at least one substring is non-empty and no test matches across all selected packages or bare inputs, the command exits `1` after successful preparation.
  The error names the packages, the number of tests discovered and all filters, with a reminder about literal matching when a filter contains `|`.
  When at least one test was discovered and a non-empty filter is a substring of a source file name (tests included) of the selected packages or bare inputs, the error adds that `--filter` matches test names, not file names, lists up to 5 matching file names (`, ... (+N more)` beyond), and points to `--no-run --json` to list test names.
  Under `--json` this is a single `{"ok":false,"error":"..."}` document.
  Pass `--allow-empty` for an intentionally empty shard.
  This check does not apply to `--no-run` or `--affected-from`.
  With a non-empty filter, the text result appends `; N filtered out` and the JSON test report adds `"filtered_out":N`, counting tests excluded by name before affected-test selection.
  The existing `total`, `passed` and `failed` counts cover only tests run.
- **Per-test timing observability (`--timings`)**: optional flag reporting microsecond-precision per-test execution durations and phase totals without altering default `pionc test` or `pionc test --json` output (without `--timings`, `--json` stays byte-for-byte deterministic across `--jobs` and omits all timing fields).
  `--timings` is mutually exclusive with `--no-run` (exits `1`, reporting `--timings and --no-run are mutually exclusive`).
  On native targets, the same cached `testbin` executable supports both untimed (`bin -2 <token> <i0> ... <ik>`) and timed (`bin -3 <token> <i0> ... <ik>`) protocols so `pionc test` and `pionc test --timings` share 100% of `testbin` CAS entries with zero recompilation.
  In `-3` mode, the harness brackets each test body with `pion_clock_monotonic_us()` and flushes `<token>\t<dur_us>\n` after each completed test plus the final `<token>\n` at `@done` (`bin -3 <token> -1` is refused with exit code `1`).
  Single-test, `--isolate`, and Phase 3 isolated replays also invoke `-3` under bounded head+tail capture and fall back to child wall-clock microseconds when a test crashes or exits early without emitting its token.
  On `--target wasm32`, batched runs invoke `node pion_wasm_rt.mjs --pion-test-batch-timed <token> <wasm> <idx>...`, emitting `<token>\t<idx>\t<exit code>\t<dur_us>\t<chunks>\n` via `process.hrtime.bigint()`, while single-test and isolated runs record child wall-clock microseconds.
  With `--json --timings`, each `tests[]` element adds `"duration_us"` (non-negative integer microseconds) and `"duration_ms"` (`duration_us / 1000`), and the top-level report adds `"timings":{"build_ms":B,"run_ms":R,"tests_us":T}` (workspace/package reports additionally include `"packages":[{"package":"...","tests":N,"tests_us":U},...]` aggregated by package name in deterministic first-seen order for every package with executed tests).
  On native targets with more than one job and no `--events`, building and running overlap (`--timings` included): `build_ms` then ends at the last test binary link and `run_ms` starts with the first test unit, so the two can overlap.
  In text mode with `--timings`, each test line appends ` (X.Yms)`, followed after the summary line by `timings: build=<B>ms run=<R>ms tests=<T.X>ms`, up to 10 `slowest tests:` sorted by descending `duration_us` (stable tie-break by original order), and in multi-package workspaces (`> 1` package) up to 10 `package timings:` sorted by descending `tests_us`.
- **Live test progress** (`--events <path>` or `--events=<path>`) writes NDJSON to a separate regular file, leaving text and `--json` reports unchanged.
  Empty paths, `-`, directories, symbolic links, protected inputs (including an affected-test baseline), the active CAS, the `--write-reach` destination and use with `--no-run` are errors.
  The runner probes the output directory before compilation and atomically publishes the complete first line only after input checks, builds and runner preflight succeed.
  A rejected filter, failed build or unavailable runner leaves the destination untouched.
  As with `--write-reach`, use a new path when external inputs cannot be exhaustively enumerated.
  Every line is an object with `event` and an integer millisecond timestamp `ts_ms`.
  Workers serialize and flush complete lines directly, so an interrupted run can be inspected without waiting for other workers or for the final report.
  - `run_start` follows the last build (streaming disables build/run overlap) and gives `target` (`native` or `wasm32`), selected `total`, `packages` (only packages with selected tests, in report order, `[""]` for selected bare inputs and `[]` for an empty selection), effective `isolate`, `jobs` and `build_ms`.
  - `unit_start` precedes a child process and gives a run-unique integer `unit`, `phase` (`run` for initial dispatch including explicit isolation, `continue` for a resumed batch, `isolate` for fallback), `pkg`, zero-based package `indices` and corresponding `tests` in execution order.
  - `unit_done` repeats those fields after the child exits and adds `duration_ms`, `ok` (all tests passed), settled `passed` and `failed` counts and `rerun` (tests sent directly to isolation).
    A native batch crash credits only its completed prefix, defers the failed test to isolation and leaves any continuation tail uncounted until it runs.
  - `summary` gives test outcome `ok`, final `total`, `passed`, `failed`, `isolated_reruns` (fallback processes only), `build_ms` and `run_ms`.
    An allowed empty selection emits only `run_start` and a successful zero-test `summary`.
- **Build-only test inspection (`--no-run [-o <out>|--output <out>]`)**: compiles and links the selected test binary(ies) (native host or `--target wasm32`, sharing the exact same `testbin` / `testmeta` CAS entries as normal `pionc test` for pure-Pion packages without requiring `node` for `wasm32`;
  packages with native external `[link]`/`[link.test]` inputs — `c_sources`, `rc_sources`, `objects`, `libs` / `-l`, `search_paths`, `flags`, `frameworks`, or external linker search env — still reuse cached Pion `.o`/`.objs`/`.pionstub` artifacts while compiling C/C++/RC inputs and linking the test binary fresh so external preprocessor, precompiled-header, inline-assembly, response-file, autolink, or external-library inputs can never serve a stale binary) and exits without executing any test.
  Under `--json`, prints `{"ok":true,"no_run":true,"target":"...","release":bool[,"wasm_rt":"..."],"packages":[...],"binaries":[{"package":"...","binary":"...","env":{...},"tests":[...],"selected":[...]}],"deps_skipped":N}` where `tests` is the compiler's exact ordered test list matching 0-based argv indices (`<binary> <idx>` or `node <wasm_rt> <binary> <idx>`), `selected` lists the indices matched by `--filter`, `"binary"` and `"wasm_rt"` resolve relative paths against the working directory using host OS path rules so manifest consumers can invoke `<binary> <idx>` or `node <wasm_rt> <binary> <idx>` from any working directory, and `"wasm_rt"` is emitted only when the resolved Wasm runtime script exists on disk.
  Every returned CAS `testbin:` / `testmeta:` entry, and the test object (`testbin:<okey>.o` or its `objs-v2` manifest and chunks) the `testmeta:` entry names, is preserved via `keep_keys` during that invocation's post-run eviction (a binary linked fresh is not a CAS entry, while its `testmeta:` entry and test object are);
  for deferred or cross-process sharded runs against a bounded-quota `PION_CACHE_DIR`, export each package binary via `-p <pkg> -o <caller-owned-path>`. Optional `-o <out>` / `--output <out>` (valid only with `--no-run`) atomically copies the built test binary out of CAS to `<out>` (applying `.exe` on Windows native targets, `chmod 0755` + ad-hoc codesign on macOS) and reports its directly-executable path (resolving relative `<out>` against the working directory) as `"binary"`;
  it fails cleanly when 0 or `> 1` test binaries were built, or when `<out>` (or its final `.exe` path) is a directory, overlaps any loaded manifest, lockfile, Pion source, declared `[link]`/`[link.test]` input (including existing target-OS `search_paths`+`libs` archives/libraries and `@file` response flags), C compiler-tracked header dependency, or selected toolchain/runtime/runner artifact (`pionc`, `PION_QBE`, `CC`, `CXX`, Apple `clang`/`ld`/`codesign`, `PION_RT_LIB`, `PION_RT_SIMD_LIB`, `PION_RT_CLI_LIB`, `PION_WASM_RT`, `wasm-opt`;
  resolved with OS filesystem semantics), or targets any already-existing file when external native/C/link inputs are present (`c_sources`, `rc_sources`, `objects`, `search_paths`, `libs` / `-l`, external linker flags, `LIBRARY_PATH`, Linux `LD_RUN_PATH`, or Windows unsafe `LIB`/`LINK`/`CL`;
  atomic create-exclusive is used so the caller must export to a new path or remove the previous output first, while pure-Pion packages allow replacing existing non-input files).
- **Default package selection**:
  - Single package target (a directory with `pion.toml` that is not a `[workspace]` root): defaults to testing only that package itself (`--no-deps` behavior);
    local `path` dependencies are built/checked as needed but their own `test` blocks are skipped unless `--deps` is passed.
    `--no-deps` and `--only-pkg` remain accepted as explicit aliases.
  - `[workspace]` root target: defaults to testing `[workspace].default-members` when declared, or all workspace members otherwise (hybrid roots include themselves unless `default-members` omits `"."`);
    non-default members are not loaded unless reached as a dependency or explicitly selected.
    Local `path` dependencies outside the selected member set are skipped unless `--deps` is passed.
    `--workspace` overrides `default-members` to load and test all `[workspace].members` (from a workspace root or any member subdirectory;
    mutually exclusive with `--package` / `-p`, compatible with `--exclude`, and fails closed on standalone packages without an enclosing `[workspace]` or bare file targets).
  - `--deps` recursively tests every local `path` dependency in the resolved graph (packages from the git cache are always excluded). `--package <name>` / `-p <name>` may be repeated to restrict testing to the named packages (mutually exclusive with `--deps` / `--no-deps`). `--exclude <name>` may be repeated to subtract named packages from the selected set (compatible with default selection, `--deps`, `--no-deps`, and `--package`);
    unknown `--package` or `--exclude` names fail immediately before compilation.
    Multiple member directories belonging to the same enclosing `[workspace]` (`pionc test ws/pkg_a ws/pkg_b ...`) coalesce into one workspace load, parallel DAG build, and unified test worker pool while preserving CLI package order.
    Separate roots (independent packages, a `[workspace]` root next to an outside package, or a root that is also another root's `path` dependency) still load separately, but a package reached from several of them is built and tested once: its test identity is its canonical directory plus its resolved test graph (every package of its test closure, `[dev-dependencies]` included, by identity, manifest name and resolved edges), and it is prepared and run by the first root that selects it and reported at the first CLI slot that reaches it, so `--jobs 1` and `--jobs N`, text and `--json`, native and `wasm32`, and `--no-run` agree.
    A local package's identity is its canonical directory, and a git or standard library package's is its source (URL, revision, subdirectory, name), never the cache directory it was loaded from, which a cold cache moves from `sparse/<rev>` to `checkouts/<rev>` mid-run.
    Roots whose own `pion.lock` (or sources) resolve that package's graph differently keep one run each.
    In text mode a root that fails to prepare never drops a shared package: a later root reaching it tests it.
- One pass over the workspace: the package graph is loaded, CAS-built and interface-checked once;
  packages without (matching) tests stop after type checking.
  Each selected package first probes a source-level test metadata cache `$PION_CACHE_DIR/testmeta/<test_src_key>.tsv` (indexed as `testmeta:<test_src_key>.tsv`),
  where `test_src_key` (`testsrc_v6`) hashes the semantic `front` fingerprint (§6 "Compiler Fingerprint", the one the test object's key uses;
  falling back to `host_fp` when the semantic fingerprint is unavailable), `qbe_target`, `qbe_macos_ver`, package name,
  relative package + `*_test.pion` paths (no absolute directory, so a workspace copied to another path hits) and source content SHA-256s (from the single loaded in-memory snapshot),
  transitive upstream `.pionsig`/`.pionstub` hashes and dependency aliases — not the runtime library, link options, effective link context or linked objects,
  which decide only the link and are in the test binary's key below — intentionally excluding `--filter` and `--allow-empty` so different `--filter` runs share one cached `testmeta` + `testbin` entry.
  The key hashes an upstream's `.pionstub`, so it describes a test object built against that stub;
  when an upstream's non-empty stub does not load (it does not type-check where it is read) and its sources stand in, the tested package's test object is built and run as usual but no `testmeta` entry is written for the package under that key, a `NONE` entry included (an entry exists only if the same inputs loaded every stub, so a reader need not ask),
  `PION_CAS_TRACE=1` prints `[cas] testmeta=<pkg> NOCACHE stub-fallback=<upstream>,...` and `--json` reports (only when non-zero) `"stub_fallbacks":<packages>`;
  a parallel check+emit worker that cannot load such a stub (it holds no upstream sources) hands the package back to the main thread, which falls back the same way.
  A `testmeta` entry stores `NONE` for 0-test packages or the test object key `<okey>` followed by the escaped full test-name list;
  either says that the package's test view was checked clean, so an entry is published only by a run that checked that view (a package without tests included), under the key of everything that check read: a package with compile-time builtins (`include_str` / `include_bytes`, `pkg_version`, `build_define`) keeps its entries under its `K1` (§6), and the probe resolves its recorded requests again before looking any entry up (a file renamed or deleted since fails the run as a cold one would, never a HIT of the old entry);
  on `testmeta` HIT (jointly pinned and verified with `testbin:<okey>.o` when non-`NONE`, or, for a chunked test object, with its `obj/<okey>.objs` manifest and every chunk object it lists, each checked against its recorded size and SHA-256), frontend `check`, `emit`, QBE and SSA cleanup are skipped completely;
  the test binary is looked up by its link key below (relinked from the cached test object when an upstream object's content changed) and runs through the same deterministic interleaved batched / `--isolate` runner.
  A cached test binary is reused only together with its test object (both pinned and verified): an object evicted alone is compiled again and the binary relinked, so the `testmeta` entry written then names an object that exists.
  A test SSA of at least 4 MiB that the `objs-v2` chunk plan (§6, `obj/<unit or pkg key>.objs`) cuts into more than one chunk is not compiled into `testbin/<okey>.o`: its chunks compile in parallel (up to `--jobs` QBE workers, on the direct-object and the assembler path alike) into shared `obj/<chunk_key>.o` + `.cmeta` entries, reusing every chunk whose `.cmeta` verifies, and the test object is the checksum-bound manifest `obj/<okey>.objs` listing them in link order.
  On the direct-object path with more than one job and no `--events`, these chunk compiles are the first items of the build/run worker pool, which then links the other test binaries and runs cached tests while the last chunks compile, never running more than `--jobs` workers at once.
  A chunk object that is missing, truncated or bit-flipped (same size, different SHA-256) fails the joint pin, so the `testmeta` probe misses and the miss recompiles only that chunk.
  A run that cannot pin persistently or lock the index compiles the chunks into a build-private directory and publishes neither chunks, manifest nor `testmeta`;
  when the manifest cannot be written or published, the run still links and runs from the compiled chunks and only skips that package's `testmeta` entry.
  A test SSA of at least 4 MiB that stays one chunk takes the single-object path below.
  `PION_CAS_TRACE=1` prints `[cas] test=<pkg> chunks=<n> hit=<h> miss=<m> okey=<prefix>` for a chunked test object it compiles.
  On miss, each tested package's test object is cached under `$PION_CACHE_DIR/testbin/` keyed by `sha256(compiler_fp | testobj_v4 | target | sha256(test SSA))` (the semantic `front` fingerprint) (with generated test SSA streamed directly to a temporary file and cleaned up after compilation), and its linked test binary by that object key plus every linked dependency object's content SHA-256 (`drv_cas_obj_sha256`, memoized in `obj/<key>.osha` for CAS objects, streaming `pion_cli_sha256_file` for external objects — zero `mtime`) and the link libraries (with `libpionrt.a` participating by content SHA-256 via `compiler_fp`) — a dependency rebuilt into different bytes relinks the binary, one rebuilt into identical bytes keeps it.
  `testmeta` is written only after `check` succeeds with zero diagnostics and (when tests exist) `testbin` compiles and links cleanly:
  for a binary that is cached it is written at once, otherwise staged before the build pool (its key pinned with the job's object and binary before any worker starts, so a concurrent LRU pass never evicts it) and renamed into place by the worker that publishes that package's test binary, so a run killed later keeps it (its index row is then adopted, see the CAS sweeper above).
  Both `testbin/` and `testmeta/` entries are LRU-tracked in `index.tsv` and evicted with the rest of the CAS.
  Neither `testmeta` nor the test object reads a link input, so both are probed and published whether or not the test binary may be cached:
  a package whose binary is never cached (the `nativebin:` rule of §6 — unverified or indirect `[link]` `objects`, `search_paths`, unsafe `libs` or flags, unsafe autolink directives, a `LIBRARY_PATH` not proven to hold only plain static archives and no implicit library, Linux `LD_RUN_PATH`, Windows `LINK`/`CL`/`LIB` —, a C stub compiled without a CAS key, or any external link input under `--no-run`) still hits `testmeta` and its test object and only relinks the binary, on every run.
  `PION_CAS_TRACE=1` then prints `[cas] test=<pkg> BYPASS bin=<key> okey=<prefix> obj=<HIT|MISS> reason=<r>`, where `<r>` names the first failing check: `priv_tb` (no persistent pin or index lock), `cstub`, `autolink`, `search_paths`, `objects`, `LIBRARY_PATH`, `LD_RUN_PATH`, `win_link_env`, `win_lib_env`, `lib`, `win_cwd_lib`, `flag` or `no_run_ext`.
- Multi-package frontend `check+emit`, C stub compilation (`c_sources`, keyed by package name + normalized source path so same-named stubs never collide and link order stays deterministic;
  both `pionc build` and `pionc test` compile workspace `c_sources` misses in parallel bounded by `--jobs <n>`), missing test binary compilation/linking, and isolated per-test child-process execution all run in parallel bounded by `--jobs <n>` OS threads (default `$PION_JOBS`, else capped at host CPU count (max 16));
  results are reported in deterministic package order, then test order, so `--json` output is byte-for-byte identical for any `--jobs`. `PION_CAS_TRACE=1` prints per-phase `[test]` timings on stderr.
  Its run summary `[test] run=<ms>ms units=<u> fallbacks=<f> bisects=<b> overlapped=<k>` counts the test processes (run units) a worker ran right after building their binary, while other builds were still going (`overlapped`), the other run units (`units`), the isolated reruns (`fallbacks`) and the bisections (`bisects`);
  with several packages it is preceded by one `[test] pkg=<name> tests=<n> units=<planned batches>` line per package.
  With `--jobs` above 1 on a POSIX host, `pionc build` looks the workspace `c_sources` up in the CAS before the package DAG starts and compiles the misses in a `pionc --internal-cstub-runner` child process while the DAG builds, so the parent stays single-threaded and keeps its copy-on-write DAG workers.
  The DAG and the runner each run at most `--jobs` jobs at a time (so at most twice `--jobs` while both run);
  the runner schedules C++ and the largest files first and leads a process group of its own, which every compiler it starts joins.
  The runner keeps each compiler's output;
  after the DAG, `pionc` waits for the runner (the group leader), prints that output in topological order up to the first failure and publishes the objects in that order, so for the same inputs and toolchain the objects, link order and binary are byte-identical to `--jobs 1`, which compiles them after the DAG in-process.
  A Pion error is still reported first and alone: the runner's process group is killed and the runner reaped, and its kept output dropped, before `pionc` returns.
  When the runner exits without a complete, readable result, its process group is killed before it is reaped (unless it exited with 0), its output is dropped, and the misses are compiled in-process in a fresh staging directory;
  when it cannot start, they are compiled in-process in the staging directory it never used.
  The runner holds the read end of a pipe whose only write end is in `pionc`: when `pionc` is gone, however it ended, the runner reads end-of-file, kills its process group (itself and every compiler it started) and exits, so no compiler keeps running after the build is gone (the kill is asynchronous, not part of `pionc`'s exit).
  `pionc test` (native targets) does the same with the `c_sources` it needs (production `[link]` ones of the needed packages and the `[link.test]` ones of the packages under test): it resolves the runtime, looks them up and starts the runner before the needed packages build, and collects it after them, before the test packages are checked.
  An error of the runtime resolution or the lookup is reported only after the needed packages built, and a Pion error of theirs comes first and alone, as with `--jobs 1`.
  Collected output follows the in-process compile: without `--json` the kept compiler output is printed on stderr up to the first failure;
  with `--json` the runner starts each compiler as the in-process compile does (no shell, its output captured and bounded) and keeps only a failed compile's output, none is printed, and the first failure's error carries the same excerpt, so stdout stays one JSON document, byte-identical to `--jobs 1`.
- Single-file JSON output: `{"ok":bool,"passed":N,"failed":M,"tests":[{"name":"...","ok":bool[,"output":"..."]}]}`
- **Per-test failure output attribution**: native batches run under `pion_cli_exec_env` capture mode 3 (unbounded stdout capture with stderr redirected to the null device), preventing parallel batch workers from leaking interleaved raw panic lines or corrupting progress tokens while preserving arbitrarily large passing stdout.
  Native isolated child processes (`--isolate`, single-test units, and Phase 3 isolated reruns of failed batch tests) capture combined stdout and stderr via capture mode 2 (up to 8192 bytes).
  Output exceeding 8192 bytes is cut at a UTF-8 boundary and ends with `... [output truncated]\n`.
  In text mode, each failing test's non-empty captured output is printed in deterministic package/test order directly below its `test <name> ... FAILED` line under a `--- <name> output ---` header.
  In `--json` mode, each failing test object includes an optional `"output"` string field only when its captured output is non-empty, while passing test objects omit `"output"`.
- **Failing toolchain steps under `--json`**: while `pionc test --json` builds test binaries, each toolchain process (`qbe`, `qbe --obj-batch` and its worker processes, `clang -cc1as` / `cc -c -x assembler`, `ar`, the linker, `c_sources` and `rc_sources` compilers) gets stdin on the null device and one pipe for both stdout and stderr (`pion_cli_exec_env` capture mode 2 in `libpionrt_cli.a`), so nothing it prints reaches `pionc`'s stdout or stderr (a `[test] build_bin` executable is built like `pionc build`, with inherited stdio).
  When it fails, `"error"` names the step with its real exit code (POSIX `128 + signal` for a signal, `127` when it could not start;
  a Windows status such as `0xC0000005` also in hex) followed by `: ` and the first 2048 bytes of its trimmed output (cut at a UTF-8 boundary, then ` ... [<n> more bytes]`), e.g. `qbe failed with exit code 42 on <ssa>: <output>`.
  Capture mode 2 keeps at most 8192 bytes of the output in memory (the rest is read and discarded, so the tool never blocks on a full pipe);
  output beyond that ends the excerpt with ` ... [output truncated]` instead of a byte count.
  Without `--json` the process inherits `pionc`'s stdio and the message carries no output excerpt.
- Package / workspace JSON output: `{"ok":bool,"total":N,"passed":N,"failed":M,"deps_skipped":K,"packages":["..."],"tests":[{"pkg":"...","name":"...","ok":bool[,"output":"..."]}]}` where `deps_skipped` counts skipped local `path` dependency packages (excluding git-cached packages;
  `0` under `--deps` or `--package`), once per canonical directory across all command-line roots and not at all when another root tests that package.
  When `[test] build_bin` built anything, this object and the `--no-run --json` one end with `"test_bins":[{"package":"...","env":"PION_TEST_BIN_<name>","path":"<absolute binary path>","pkg_dir":"<absolute package dir>"}]` (absent otherwise). In human-readable mode, when `deps_skipped > 0`, a trailing line `note: skipped K local path dependency package(s); pass --deps to also test them` is printed.
- **Reachability-based affected test selection (`--write-reach <path>`, `--affected-from <path>`, `--explain`, `--allow-unverified-baseline`)**:
  - Supported for native `pion.toml` package and workspace runs only; passing `--write-reach` or `--affected-from` with `--target wasm32` or bare `.pion` file targets fails immediately.
  - `--write-reach <path>` cannot be combined with `--filter` and is compatible with `-p` / `--exclude` / `--no-deps` / `--deps` / `--no-run`.
  - `--affected-from <base> --write-reach <out>` reads the baseline before testing and reuses the current fingerprints to write a complete snapshot of the requested packages, including unchanged tests and packages that fell back to a full run.
    Both paths may name the same file, including through a symlink.
    Duplicate test names in the baseline force a full run of that package and allow a clean replacement.
    A missing baseline selects all candidates and a successful run initializes it when the paths coincide.
  - `--explain` and `--allow-unverified-baseline` require `--affected-from`.
  - The pure-test result cache (`testres/`, below) also scans and writes `.reach` sidecars on every native package or workspace run that executes tests.
    With `--no-test-cache` (or `PION_NO_TEST_CACHE=1`), `--no-run`, `--events`, `--target wasm32` or a bare `.pion` target, and without `--write-reach` or `--affected-from`, zero reachability scanning and zero `.reach` sidecar writes occur.
    Compilation SSA, objects and every linked program are byte-for-byte unchanged either way (sidecars are separate CAS files).
  - **Sidecars (`reach-v1`) and warm-cache rebuild (`reach_missing`)**: when active, each compiled dependency unit/chunk writes `$PION_CACHE_DIR/ssa/<key>.reach` and each test object writes `$PION_CACHE_DIR/testbin/<okey>.reach`, each carrying its bound object key and a full payload SHA-256 checksum.
    Local symbols are scoped by the host-path-independent four-tuple `(stable_pkg_id, logical_unit_id, chunk_idx, kind, sym)` (with test objects in `(stable_pkg_id, "testobj", 0)`).
    When hashing `pion_test_fn_<i>` definitions, the numeric index is stripped so inserting a test above does not disturb existing tests.
    Strict `noline` normalization (`noline-v1`) strips only the `w <line>` immediate following `$pion_cstr_<id>` (or its chunk-promoted `$pion_pkg_u<8hex>_pion_cstr_<id>` form) on `call $pion_panic(` and `call $pion_debug_assert(` lines;
    all other calls, data, and comments are hashed verbatim.
    Each test's fingerprint (`test_fp`) hashes its iterative Tarjan SCC closure (`H_scc`), the ordered `init_consts` root sequence invoked by test `$main` (`init_order_fp`, order-preserving),
    and when opaque native code is linked, the exported C callback roots (`extern "C" fn`) and non-framework `export data` roots (excluding chunk-promoted internal `pion_pkg_u<8hex>_*` symbols).
    **FFI boundary contract**: native C code may call back into Pion only through `extern "C" fn` and read exported static data;
    calling internal mangled Pion symbols directly is outside the supported contract.
    On a warm CAS `.o` or `testmeta` hit whose `.reach` sidecar is missing, `pionc` re-emits SSA only (skipping QBE) to rebuild `.reach` and reports `reach_missing` in CAS traces;
    if reconstruction fails or checksums/keys mismatch, the package fails closed and never writes `"verified": true`.
  - **Overwrite protection and snapshot format (`reach-snap-v1`)**: `--write-reach <path>` refuses to target a directory, any loaded manifest/lockfile/source/embedded/C-header/link/toolchain input, the `--no-run -o <out>` path, or any path inside the active CAS directory;
    when external native/C/link inputs cannot be exhaustively enumerated, it follows the same fail-closed rule as `--no-run -o` and refuses to overwrite any existing file at `<path>`.
    Snapshots are published atomically by renaming a same-directory temporary file after success.
    Preparation errors, failed tests, duplicate test names in current sources or incomplete fingerprints leave any existing snapshot byte-for-byte unchanged.
    A successful run writes `"verified": true` exactly when tests were enabled and either the baseline was verified or no tests were skipped by reachability across all packages.
    Both `--no-run` and skips based on an unverified baseline write `"verified": false`.
    Format: `{"format":"reach-snap-v1","hash_mode":"noline-v1","verified":bool,"packages":[{"package":"...","stable_id":"...","env_fp":"<sha256>","tests":[{"name":"...","fp":"<sha256>"}]}]}`.
  - **Selection before linking, 0-selected short-circuit, `--filter`, `--no-run`, and `--json`**: `--affected-from <path>` diffs each package before linking its test binary against post-`--filter` `candidates`
    (`--filter ""` matches all tests; only a non-empty filter with no match yields `0` candidates; fallback restores only `candidates`).
    When `selected == 0` and `--no-run` is not set, linking and process startup for that package are skipped while its summary still appears in `selection.packages`.
    Under `--no-run --affected-from --json`, binaries are still built (preserving `-o` semantics) with `binaries[].selected` carrying the selected indices (`[]` when none).
    Under `--affected-from --json`, a top-level `"selection"` object is appended while keeping top-level `"packages"` as `Array[String]`:
    `{"mode":"affected","rules":"affected-v1","hash_mode":"noline-v1","baseline":"<path>","packages":[{"package":"...","fallback_reason":null|"<reason>","candidates":N,"selected":M,"skipped":K,"reasons":{"changed":C,"added":A,"fallback":F}}],"why":[{"pkg":"...","name":"...","reason":"changed"|"added"|"fallback"}]}` (`why` is emitted only with `--explain`).
  - **Fail-closed `fallback_reason` values**: `baseline_missing`, `baseline_corrupt`, `baseline_unverified` (unless `--allow-unverified-baseline` is passed), `package_missing`, `env_changed`,
    `link_input_incomplete` (unverified, unreadable, or indirect `[link].objects` such as thin archives, linker scripts, `.res`, import libraries, `/GL` LTCG, `ET_DYN`, `MH_DYLIB`, or unsafe autolink directives;
    non-system/path `libs`, `search_paths`, non-whitelisted `flags` including `-all_load`, or untrackable linker environment variables),
    `reach_unavailable`, `reach_corrupt`, `reach_mismatch`, `dup_export`, `dup_test_name`, and `opaque_native_exports`.
    `env_changed` covers toolchain, `release`, `-D`, `cli_libs`, `[test] build_bin` executables, C/RC objects, link options, and effective link context.
- **Pure-test result cache (`testres/`)**: on a native package or workspace run that executes tests, a test whose verdict is a function of its code alone records its pass, and an unchanged pass is reported again without linking the test binary or starting a process.
  - **Static purity (`test_pure`, fail-closed)**: over the same Tarjan SCC DAG as `test_fp`, bottom-up, an SCC is pure when every successor SCC is pure and every external leaf symbol (defined in no bound unit) is on an exact allowlist of deterministic runtime entry points: allocation and RC, `String`/`StringBuilder`/`Array`/`Bytes`/`Map`/box helpers, number formatting and parsing, `pion_sha256_hex`, `pion_panic`/`pion_panic_oob`/`pion_debug_assert`, the `pion_simd_*` kernels, `pion_math_*` and libm, `mem*`, the `pion_mt_flag` read and the compiler's top-level initializer guard `pion_once_call` (its initializer is an edge, so it is checked too).
    Every other leaf is impure: the clock (`pion_clock_monotonic_us`), `World` IO (`pion_world_*`), files, sockets, polling, sleep, `scope`/`spawn`, mutexes, channels, atomics, thread-locals (`pion_tl_get`), raw pointers, allocator statistics, panic hooks, reads of a mutable `!Send` top-level global (`pion_rc_mg_load`, so state one test leaves for another is never cached) and any user `extern "C"` symbol.
    A test is pure when its own SCC is pure, every `init_consts` root its `$main` runs resolves to a pure SCC, and the package links no opaque native code (`c_sources` stubs or `[link]`/`[link.test]` libraries, objects, frameworks, flags or search paths).
  - **Package gates (fail-closed: the package runs every test)**: `--no-test-cache` / `PION_NO_TEST_CACHE=1`, `--no-run`, `--events`, `--target wasm32`, bare `.pion` targets, unavailable or corrupt `.reach` sidecars, `link_input_incomplete`, opaque native code, `[test] build_bin`, `stub_fallbacks`, a CAS without pins (private test-binary directory), and duplicate test names (`dup_test_name`).
  - **Key and entry**: `testres_key = sha256("testres-v1|" + host_fp + "|" + qbe_target + "|" + ("1" | "0" for --release) + "|" + env_fp + "|" + test_fp)`, with `env_fp` and `test_fp` as for `--write-reach`;
    the entry is `$PION_CACHE_DIR/testres/<testres_key>` holding exactly `pass-v1\n` (index key `testres:<testres_key>`), written only for a test that passed in its own batch (never a failure, and never a pass recovered by an isolated rerun).
    It is written in place (never through a symlink): a reader accepts only a regular file with exactly that content, so a torn, truncated or foreign entry is a miss.
  - **Before linking**: when every selected test of a package hits, its binary is neither linked nor started;
    otherwise only the missing and impure tests run.
    Results keep test order: text lines, `--json` objects (`ok:true`, no `output`) and `--timings` (`0.0ms` for a cached test) are those of a run that executed them.
  - `PION_CAS_TRACE=1` prints `[cas] testres=<pkg> hit=<H> miss=<M> impure=<I>` per package, with ` reason=<gate>` when a gate keeps the package uncached.
  - Residual nondeterminism the static check cannot see (for example a verdict that depends on per-process seeded `Map` iteration order) makes a test flaky already;
    `testres/` then records its first pass.
- **Test process environment**: every test process (native batches, `--isolate` runs and their fallbacks, `--jobs` parallel units, and the Wasm32 `node` runner) starts with stdin on the null device (`/dev/null` / `NUL`, so a test reading stdin gets EOF instead of waiting on the terminal) and, for a `pion.toml` package, with its own `PION_TEST_PKG_DIR` (the absolute directory of the package's `pion.toml`) and `PION_TEST_BIN` (the package's executable when it declares `[test] build_bin = true`;
  removed from the environment otherwise, so a caller's value never reaches another package). These are set per process (`pion_cli_exec_env` in `libpionrt_cli.a`;
  `libpionrt.a` is unchanged), so a test sees the same values whether its package is tested alone or together with others, serially or in parallel.
  Bare `.pion` targets get both variables removed.
  No extra process is started.
- **Program under test (`[test] build_bin = true`, §6)**: for every tested native package that declares it (not under `--target wasm32`, where no test can start a process), `pionc test` (with `--no-run` too) first builds the package's own executable exactly like `pionc build` would for the same `--release` / `--dev` and target (same CAS `bin/` entry, pinned for the run, so an unchanged package costs a cache probe and an edited `main` is rebuilt before any test runs) and passes its absolute path as that package's `PION_TEST_BIN`. To start another package's program, every process of the run also gets `PION_TEST_BIN_<name>` and `PION_TEST_PKG_DIR_<name>` for each declaring package — `<name>` is the package name with every byte outside `[A-Za-z0-9_]` replaced by `_`;
  two declaring packages that map to the same `<name>` are an error (cargo's `CARGO_BIN_EXE_<name>`). Runs with no declaring package build nothing.
  A declaring package without a top-level `fn main` (found by parsing its production sources, whatever the layout or attributes) fails before building with `E_TEST_BUILD_BIN_NO_MAIN` (text: `error[E_TEST_BUILD_BIN_NO_MAIN]: package ...`;
  `--json`: `{"ok":false,"code":"E_TEST_BUILD_BIN_NO_MAIN","error":"package ..."}`), naming the fix (add `fn main(w : World)` or drop the key);
  a build failure of the program is reported as `[test] build_bin: building package `<name>` failed: ...`. `--no-run` states the environment each test binary needs: `--json` gives every `binaries` entry an `"env"` object (`{"PION_TEST_PKG_DIR":"...","PION_TEST_BIN":"..."}`, only the variables that are set), text mode prints an `env: KEY=VALUE ...` line under each binary.
  `std/cmdtest` (§7) reads these variables.
- JSON error contract: under `--json`, stdout is always a single valid JSON document with non-zero exit code on failure — infrastructure, argument, manifest, `--package`, build/QBE/C-stub/link, and runner errors emit `{"ok":false,"error":"..."}` (or compiler diagnostic JSON `{"ok":false,"diagnostics":[...]}`), never empty stdout and never partial test output followed by an error document.
- Built-in constructors `StringBuilder::new()`, `Map::new()`, `Array::new()` require 0 arguments;
  `Bytes::new([len])` and `Channel::new([cap])` take 0 or 1 positional `Int` argument;
  `Mutex::new(v)` and `Strong::new(v)` take 1 positional argument, `Weak::empty()` none;
  `AtomicInt::new(v)`, `StringBuilder::with_capacity(cap)`, `Map::with_capacity(cap)`, and `Array::with_capacity(cap)` take 1 positional `Int` argument.
  Arity violations report `E_ARITY_MISMATCH` and named arguments are rejected (`E_TYPE_MISMATCH`).
- Additional diagnostic codes:
  - `E_PRIVATE_SYMBOL`: accessing a non-`pub` function, struct, enum, method, or constant from an imported package.
  - `E_IMPORT_CYCLE`: cyclic package dependency detected across `pion.toml` manifests.
  - `E_UNKNOWN_PACKAGE`: importing or depending on an undeclared package (including a `[dev-dependencies]` entry imported under `build` / `run` / `check`, which never load them, and imported by a production file under `check --include-tests`).
  - `E_DEV_DEPENDENCY_IMPORT`: a non-`*_test.pion` file imports a `[dev-dependencies]` entry (reported by `pionc test` / `pionc lint`; the fix is moving it to `[dependencies]`).
  - `E_DUPLICATE_C_SYMBOL`: two `extern "C" fn ... { ... }` definitions across packages export the same C symbol name.
  - `E_RESERVED_RUNTIME_SYM`: an `extern "C" fn` declaration (or `#wasm_import("pion_rt", ...)`) attempts to bind or export a reserved `libpionrt.a` World/OS I/O, clock, RC, managed allocation, concurrency, TLS, or raw string ABI symbol (`pion_world_*`, `pion_tcp_*`, `pion_poll_*`, `pion_sleep_ms`, `pion_fs_mmap_ro`, `pion_fs_write_atomic_bytes`, `pion_clock_monotonic_us`, `pion_rc_*`, `pion_destroy_obj`, `pion_alloc`, `pion_alloc_uninit`, `pion_str_from_cstr`, `pion_tl_*`, `pion_enter_mt`, `pion_once_call`, `pion_scope_*`, `pion_spawn*`, `pion_mutex_*`, `pion_chan_*`).
    `pion_rt_trim`, `pion_rt_trim_thread`, `pion_rt_allocator_stats`, `pion_rt_allocator_slab_classes`, `pion_ptr_alloc`, and `pion_ptr_free` remain allowed as public runtime contracts.
  - `E_DUP_DEF`: duplicate top-level declaration, struct field, enum variant, trait/impl method, type parameter, non-wildcard (`_`) parameter name in a function, inherent/trait/impl method, `extern "C"` function, or closure, or duplicate non-wildcard (`_`) binding in a single `let (...)` tuple destructuring, `for idx, val in ...` loop, `match` arm pattern, or `is` pattern.

### 5.4 `pionc doc [-p/--pkg/--package <name>]... [--filter <substr>] [--target <t>] [--json] [path...]`
- `{"packages":[{"name":"json","items":[{"kind":"use|struct|enum|trait|impl|extern_fn|fn|const","name":"...","sig":"...","file":"...","line":3}]}]}` — one entry per package (workspace: dependencies first);
  `impl` items are always listed, everything else only when `pub`.
  - When a `pub use` re-export resolves to an item in a loaded dependency package (including chained `pub use`), JSON adds `"target_sig":"..."` and text appends `  // -> <target_sig>`.
  - When an item (or a `pub use` target) has a `///` doc comment immediately above it (skipping `#...` attributes and bare `///|` separators), JSON adds `"doc":"..."` with the first non-empty doc line and text appends it inline (`// <doc>`, or `| <doc>` after `-> <target_sig>`). Both optional JSON fields are omitted when empty.
- Filtering: repeatable `-p` / `--pkg` / `--package` selects packages by declared name or canonical ID (and in workspace mode parses only the selected packages plus their transitive dependencies;
  an unknown package name exits `1` with code `E_UNKNOWN_PACKAGE`);
  `--filter <substr>` keeps items matching `<substr>` case-insensitively in `name`, `sig`, `target_sig`, or `doc` and omits packages with zero matches.
- Without `--json`: `package <name>` followed by one indented signature per item.
- Not to be confused with `pionc docs` (§5.11), the built-in language quick reference.


### 5.5 `pionc extract-lean --out <dir> [--pkg <name>]... [--locked] [--offline] [--json] [<path>]`
- `<path>`: a file, a package directory or a workspace root (default `.` when it has `pion.toml` / `src/`);
  `--out` is required (exit 1 otherwise).
  `--pkg <name>` (`--pkg=<name>`, `--package`, `-p`) may be repeated (preserving order and deduplicating identical names;
  an empty value such as `--pkg=` exits 1) to extract the union of those packages' `#verify` closures (and the items of their transitive dependencies they reach) in a single process.
  When `<path>` is a workspace root and every requested `--pkg` uniquely matches a local workspace member (by canonical ID or declared name), only those members and their union transitive dependency closure are loaded (unrelated workspace members and their git dependencies are not fetched, while existing `pion.lock` entries for other members are preserved).
  `--locked` and `--offline` follow standard workspace lockfile/network rules.
- The sources are fully type-checked, including the `#verify` rules (§3.4);
  any diagnostic — or an `E_EXTRACT_UNSUPPORTED` construct (§3.5) — is printed (`check --json` format with `--json`, `file:line:col: CODE: message` otherwise), nothing is written, and the exit code is 1.
- Successful extractions (zero diagnostics) are cached in `$PION_CACHE_DIR/lean/<key>.lcache` (indexed as `lean:<key>`, subject to standard CAS pinning, LRU eviction, `pionc cache stats`/`clear`/`pack-ci`, and `$PION_CACHE_SALT`), keyed by the SHA-256 of the format version, the compiler's semantic fingerprint (`drv_compute_self_fp`), and the ordered selected package closure (`lean_name`, root-extraction flag, dependency aliases/mappings, and ordered `(rel_path, sha256(source))` pairs;
  single-file/directory targets are cached by `pkg_name` and ordered `(path, sha256(source))` pairs).
  A cache hit skips parsing, type-checking, LLBC lowering, and Lean emission, verifies the trailing payload SHA-256 (silently failing open to full recomputation on any corruption), and runs the identical disk-writing (`FunsExternal.lean` protection included) and stdout / `--json` reporting path.
- Writes `<dir>/<Pkg>/{Types,Funs,FunsExternal_Template}.lean` (and `FunsExternal.lean` when absent or unmodified since the last extraction) for every package with something in the closure, upstream first;
  build them with a Lake library per package next to `lean/` (`scripts/test-lean.sh`).
  Packages whose `lean_module_name` is unique within the extracted subgraph keep their clean declared module name (e.g. `Vlib`), while colliding Lean module names (e.g. two distinct `json` sources or `my_pkg` vs `my__pkg`) are disambiguated using their canonical package ID.
- JSON output: `{"ok":true,"out":"<dir>","packages":[{"name":"vlib","lean_mod":"Vlib","files":["Vlib/Types.lean",...],"types":N,"funs":N,"externals":["opaque_len",...]}]}` (`types`: structs + enums + traits;
  `funs`: functions + constants + trait dictionaries).

### 5.6 `pionc lint [--fix] [--locked] [--offline] [--target <target>] [--workspace] [--json] [input1 ...]`
- Built-in independent linter enforcing 17 mandatory, zero-configuration `L_*` rules (no `pion.toml` `[lint]` toggles, no `--disable`/`--allow`/`--max-*` flags, no inline `#allow(...)` suppressions).
- **Target & package selection**:
  - Single file, flat file list, or directory without `pion.toml`: loads and lints the given files directly (same as `pionc check`).
  - No positional target: defaults to `"."` when `pion.toml` or `src/` exists.
  - Manifest root (single package or `[workspace]`): loads the dependency graph with `--locked`/`--offline`/`--target` in lockfile read-only mode (neither `pionc lint` nor `pionc lint --fix` ever creates or modifies `pion.lock`), then selects packages strictly by `--no-deps` canonical directory semantics (`[workspace]` root → expanded `default-members` when declared, else all `members`, with hybrid roots including themselves unless `default-members` omits `"."`;
    `--workspace` overrides `default-members` to load and lint all `members` (elevating from any member subdirectory to the enclosing workspace root, and failing closed on standalone packages without an enclosing `[workspace]` or bare file targets);
    single package → that package only).
    External git/registry dependencies and non-member `../path` dependencies are never linted or modified by `--fix`.
  - Selected packages always type-check real bodies on the exact same file set as `pionc check` / `pionc test` (never skipped via `.pionsig`). Production sources are checked first;
    if any `E_*` diagnostic occurs anywhere in the graph or selected package (production or `*_test.pion`), `pionc lint` prints the `E_*` diagnostics and exits `1` without running lint or writing disk.
  - Semantic lint rules and `--fix` edits apply strictly to active files physically owned by the selected package for the selected `--target`. Inactive `[targets]` `.pion` files in the selected package are only scanned to protect active `L_UNUSED_IMPORT` declarations from unsafe deletion (the diagnostic `fixit` names the inactive file and advises `pionc lint --target <target>`) and to enforce physical line limits (`L_FILE_TOO_LONG`);
    inactive target files are never rewritten cross-target.
    When a selected package itself declares non-empty `[targets]` rules, `L_IMPLICIT_IMPORT` and `L_UNUSED_IMPORT` retain their diagnostics and `fixit` hints with no `"machine"` edits.
    When only dependencies declare `[targets]` rules, non-derive import `"machine"` edits remain enabled, while in files containing `#derive(...)` any dependency (including transitive dependencies) whose inactive `[targets]` files may conditionally supply `Show`, `WriteJson` or `FromJson` suppresses non-duplicate import deletion and insertion `"machine"` edits.
    When a selected package (or any transitive dependency it loads) declares non-empty `[targets]` rules, `L_UNUSED_MUT` conservatively treats any `let mut` binding used as a method-call receiver as needing mutability so single-target `--fix` never breaks another target's `mut self` receivers.
  - Physical line counts (`L_FILE_TOO_LONG`) and `--fix` edit offsets are always computed against the original on-disk file text (never counting `#![verify]` / `#![no_io]` injected by `[verify]` / `[no_io] enabled = true`).
- **Output & exit code**:
  - Default / `--json`: `{"ok":bool,"diagnostics":[...][,"warnings":[...]]}` (`warnings` as in §5.1;
    diagnostics sorted deterministically by `(file, line, col, code, message)` and deduplicated;
    `edits` are stripped for non-committable targets such as symlinks).
  - `--fix`: `{"ok":bool,"fixed":N,"files":[...],"diagnostics":[...]}` (on load/argument/commit failure under `--json`: `{"ok":false,"error":"...","fixed":0,"files":[],"diagnostics":[]}`).
  - Exit code is `0` iff `diagnostics` is empty, otherwise `1`.
- **Transactional `--fix`**: collects only `L_*` edits with `applicability == "machine"` targeting non-symlink regular files physically owned by a selected package directory,
  accumulates non-overlapping edits in memory across up to 3 rounds with full production + test verification on every round,
  aborts with 0 disk writes (`fixed: 0, files: []`) if any round produces `E_*` or detects read-set drift across rounds,
  acquires the CAS-directory exclusive commit lock (`$PION_CACHE_DIR/lint-fix.lock`, failing closed if the lock cannot be acquired), verifies the full read set (selected files, manifests, `pion.lock`,
  loaded dependencies, load-time directory snapshots including nested `src/pion.toml` / `tests/pion.toml` presence,
  and per-file package ownership re-checked under the lock) is unchanged on disk before committing atomically, and checks rollback results on partial failure.
  Re-running `--fix` on a clean/fixed package is strictly idempotent (`fixed: 0`).
- **Mandatory `L_*` diagnostic codes**:
  - `L_IMPLICIT_IMPORT` (`"machine"` edit when unambiguous across the package): file uses an external package alias `alias::` without declaring `import` for it in that file.
  - `L_UNUSED_IMPORT` (`"machine"` edit when no other file in the package implicitly depends on the alias and the import occupies its own clean line): declared `import` is unused in this file or duplicated in the same file.
  - `L_UNUSED_LOCAL` (`"machine"` edit renaming single `SLet` `name` → `_name` only when `_name` does not appear anywhere in the enclosing top-level declaration or package-level `consts`/`fns`): local binding (`SLet`, `SLetTuple`, `SForRange`, `SForIn`, `match`/`is` `PIdent`) is never referenced;
    `_`-prefixed names and all parameters are exempt.
  - `L_UNUSED_MUT` (`"machine"` edit deleting `"mut "`): local `let mut` binding is never reassigned, passed as `mut <place>`, or used as receiver of a `mut self` method.
  - `L_UNREACHABLE_CODE` (no edit): statement following a statically diverging statement (`return`, `break`, `continue`, `TNever`/`never_calls` expression, all-diverging `if`/`match`, or diverging block);
    reported once per unreachable run.
    Loops (`while`/`for`) and `guard` are never treated as unconditionally diverging.
  - `L_SELF_ASSIGN` (no edit): `lhs = rhs` where both sides are syntactically identical pure `EIdent`/`EField` chains (`x = x`, `self.pos = self.pos`);
    excludes compound assignment, indexing, and calls.
  - `L_FILE_TOO_LONG` (no edit): original on-disk `.pion` file exceeds `10000` physical lines (reported at `10001:1`).
  - `L_RC_CLOSURE_CYCLE` (no edit): conservative, flow-insensitive RC reference-cycle check for closures stored back into a lexical binding they capture:
    - **Triggers**: storing a closure into a mutable binding (`f = ...`), indexed container slot (`cell[i] = ...`, `run.next[i] = ...`), built-in container method (`Array::push`/`extend`, `FixedArray::fill`, `Map::set`, `Mutex::set` — type-checked via receiver type, never user-defined methods), or single-cell / generic `Ref[T]` box field (`cell.v = ...`, `run.cell.v = ...`, where the struct either has one mutable/container field or is a generic wrapper with one mutable `T` / `Option[T]` payload field and only immutable primitive tag fields) when the closure captures that same lexical binding (including parameters and `_`-prefixed bindings).
    - **Propagation**: tracks closures directly, through enum variant constructors (`Some`/`Ok`/`Err` and verified enum variants, excluding static enum methods), tuples (element-wise for tuple destructuring), arrays, structs, blocks, `if`/`match` tails, transitive local closures, and immutable local aliases (`let b = a`). Respects lexical shadowing across parameters, `let`, `match`, `for`, and `is` bindings (including `&&` chains in any expression), plus branch isolation (`if`/`match`) and `let mut` overwrite clearing.
    - **Exemptions & conservatism**: multi-field non-cell lifecycle structs (`owner.cb = ...`, `owner.waiters.push(...)`, `owner.reopen[0] = ...`) and non-constructor call results (`after(10, cb)`) are exempt uniformly across `=`, `[i] =`, and container methods.
      Because the check is flow-insensitive without a fixpoint loop pass, later-drained queues or self-clearing one-shot callbacks are still reported, while loop-carried back-edges or mutable aliases may be missed.
  - `L_REDUNDANT_DISCARD` (`"machine"` edit deleting `let _ = ` or ` |> ignore`;
    reported only where that edit exists): a statement `let _ = <call>` (no type annotation, initializer an `ECall`/`EMethodCall` whose source starts with a plain identifier/path, no comment inside `let _ =`) or `<expr> |> ignore` (builtin `ignore`, `<expr>` not an identifier, block, `if`, `match`, `scope`, `spawn` or closure) whose discarded value has a checker-recorded, fully resolved static type other than `Never` or an error type, and that is not must-check (`Result`, `Channel::send`;
    the predicate shared with `L_IGNORED_MUST_CHECK`), and that is not a dead value `L_UNUSED_RESULT` reports (`lint_is_dead_value`: the bare statement would be reported there, so its explicit discard stays and two `--fix` rounds never disagree).
    Expression statements already drop such values, so the discard is redundant.
    `let _ = <ident>` / `<ident> |> ignore` (used to silence `L_UNUSED_LOCAL`), `let _ : T = ...` (static type assertions) and must-check discards (`Result`, required by `E_UNHANDLED_RESULT`;
    `Channel::send`, required by `L_IGNORED_MUST_CHECK`) are exempt.
    Only non-tail statements are reported, plus tail statements of the blocks the checker checks with no expected type and a dropped tail (`while`/`for`/`bench_loop` bodies and `test` bodies), so the fix never changes a block's type or the expected type a call is checked against (the tail of a `-> Unit` fn body is checked against `Unit`, which can re-bind a generic call's return type). `|> ignore` is removed together with the whitespace before it when `|>` follows code on its line, or as a whole line when `|>` starts the line and nothing but whitespace follows `ignore`;
    any other layout, and a binding named `ignore` anywhere in scope (including `is`-pattern bindings), gets no diagnostic.
  - `L_MUTEX_LOCK_UNBALANCED` (no edit): path-sensitive check (through `if` / `match` / loops, without a fixpoint) of bare `m.lock()` / `m.unlock(...)` on a receiver whose checked type is `Mutex[T]`, keyed by its place (`m`, `self.m`, `p.1`;
    aliases are not followed). Within one function, method, test or closure body it reports (1) a `return`, `?` or body end reached while a lock taken there is still held, and a `continue` or loop-body end while a lock taken in that iteration is held (the next iteration locks it again;
    `break` carries the lock out of the loop);
    (2) `m.lock()` / `m.with_lock(...)` / `m.update(...)` while `m` is already held on that path, including inside a `with_lock` / `update` callback of the same `m` (self-deadlock: `Mutex` is not reentrant);
    (3) a use of a `let v = m.lock()` binding of a non-`Send` value after `m.unlock(...)` (`m.unlock(v)` itself is fine). Paths ending in `panic` / `abort` / other `Never` calls are not reported;
    the fix-it points at `m.with_lock(...)` / `m.update(...)`.
  - `L_STRING_CONCAT_IN_LOOP` (no edit): `s = s + e`, `s = e + s` or `s += e` on a local whose checked type is `String`, declared outside a loop (`while`, `for`, `for in`, `for` range, `bench_loop`) that runs the assignment, so each iteration copies the whole accumulated string (O(N^2)). Exempt: locals declared inside the loop body;
    an assignment followed in its own block by an unconditional `return` (and, for `break`, the innermost loop: only an outer loop can repeat it);
    loops with a constant trip count (`for i in <int literal>..<<int literal>`) and loops whose condition reads `s.length()` or `s.is_empty()` (padding to a width;
    any other use of `s` in the condition does not exempt), in which case the next loop out is checked instead;
    statements after a top-level `s = <expr not reading s>` in the loop body (the string restarts every iteration;
    a reset inside an `if` / `match` does not count);
    closure bodies (walked as separate bodies);
    non-`String` `+`. `x is P` bindings in an `if` condition are scoped to its `then` block (in a `while` condition, to the loop body). Reported once per (loop, variable), at the first such assignment, naming the outermost loop that repeats it;
    the fix-it is one `StringBuilder` for the loop.
  - `L_RC_STRUCT_CYCLE` (no edit): a write that provably closes a strong reference cycle between heap objects named in one function, method, test or closure body.
    Never judged from type definitions.
    Nodes are locals and parameters of a non-`val` struct, `Array`, `FixedArray` or `Map` type;
    strong edges `u -> v` come only from this body: `let u = S::{ f: v }` / `[v]` (also through `Some`/`Ok`/`Err`, tuple, array and struct literals), `u.f = v`, `u[k] = v`, `u.xs[k] = v`, `u.push(v)`, `u.set(k, v)`, `u.insert(i, v)`, `u.xs.push(v)`, `u.m.set(k, v)` — the root's own field or element;
    stores through another object (`t.rt.ready.push(t)`, `u.a.b = v`) and `Weak[T]` / `Strong[T]` / `.downgrade()` values make no edge.
    A write `u -> v` is reported when `v` already reaches `u` over the recorded edges (or `v` is `u`). The edge set is a must-analysis: rebinding a name (`let`, `=`, pattern, loop variable, end of its block) drops its edges;
    overwriting `... .f` / an element (`= v`, `set`, `pop`, `remove`, `clear`, ...) drops every edge through a segment of that name from every local (any of them may alias);
    a call or method call that can run other code, a `mut` argument, `scope`/`spawn` and writes through untracked roots drop all edges;
    `if`/`match` keep the edges common to the branches that fall through;
    a loop body starts with no edges and after the loop every drop the body performed is applied to the pre-loop edges.
    Same-field cycles among parameters (`a.next = b; b.next = a`) are therefore not reported (`b` may be `a`). Edges are deduplicated and a body tracks at most 256 of them (later edges are dropped, failing open), so long generated bodies stay linear.
    The fix-it moves the back edge to `Weak[T]` (`Strong::new` + `.downgrade()`).
  - `L_IGNORED_MUST_CHECK` (no edit): an expression statement, or a tail whose value is dropped (a `-> Unit` function / closure body, a loop or `test` body, an `if` without `else`, branches of a dropped `if` / `match`), whose value is must-check: `ch.send(v)` on a receiver of checked type `Channel[T]` (`false`: the channel is closed and `v` was dropped), or any `Result[T, E]` (normally already `E_UNHANDLED_RESULT`). `let _ = <must-check>` and `<must-check> |> ignore` are the explicit discards: the one predicate (`lint_is_must_check_expr`) makes `L_REDUNDANT_DISCARD` skip exactly those, so the two rules are complementary.
  - `L_DEBUG_ASSERT_SIDE_EFFECT` (no edit) reports once when either argument of `debug_assert` writes outer state or performs IO that `--release` skips.
    It checks assignments, `mut` arguments, built-in mutations and effectful `World` primitives, following same-package calls up to 16 levels.
    A `World` parameter alone does not imply a write, so read-only queries such as `clock_now_ms`, `fs_exists` and `proc::pid_alive` are allowed.
    Imported and external calls are checked for `mut` arguments without inferring effects from their bodies.
    Writes to fresh locals, unknown calls and possible traps alone do not count.
  - `L_UNUSED_RESULT` (no edit;
    the fix-it says to assign the value or discard it with `let _ = ...`): an expression statement, or a tail whose value is dropped (the positions of `L_IGNORED_MUST_CHECK`), whose value is dead: its checked type is not `Unit`, `Never`, an error type or unresolved, it is not must-check, and evaluating it is observationally pure, so the statement does nothing.
    Pure expressions: literals, locals, field reads, operators on built-in types (except `/` and `%`, which may be kept to trap), struct / tuple / array / variant literals and `T::{ ..base, f: v }`, closure literals, string interpolation, the read-only methods of the receiver's own built-in method table (`length`, `copy`, `get`, `contains`, `to_string`, `is_some`, `unwrap_or`, ... — never a mutating one such as `push`, `pop`, `set`, `remove`, nor `blit_to` / `take_*` / `copy_from_*`), and calls of pure functions and methods.
    Indexing (`xs[i]`) and the trapping built-ins `code_unit_at` / `slice` / `subview` / `unsafe_to_char` are kept as bounds checks;
    a dropped `f()?`, or an expression containing an assignment, `return`, `break` or `continue`, is never dead.
    A function is pure (`P`) when it has no `mut` or `World` parameter, is not `extern`, calls no `panic` / `abort` / `debug_assert`, no function value (any name bound in the body) and no `scope` / `spawn`, writes no global and no object it did not create, and every callee is pure.
    Writes (`x = v`) are allowed only to a `let` / loop variable in scope at the write;
    field / index writes and mutating built-in methods only on a local declared once in the body, in scope at the write, whose every binding holds a fresh object (a literal, `[]`, `Map([])`, `StringBuilder()`, `xs.copy()`, or the result of a function whose every return value — tail, nested `return`s included — is fresh, `R`).
    User functions shadow the built-in `min` / `max` / `panic` names;
    a method a user `trait` adds to a built-in type, operators on user `struct` / `enum` / type-parameter values (a custom `impl Eq`), cycles and call chains deeper than 64 fail closed, and an answer cut off by that depth guard is never memoized, so it does not depend on the order summaries are first asked for.
    So `cmd.about("x")` / `cmd.flag(K)` on a value-semantics builder (`Cmd::{ ..self, args: appended(self.args, a) }`, with `appended` copying into a fresh array) are reported, while a setter writing `self.gap`, `xs.pop()`, `tcp_write(...)` or a call that may panic are not.
    Summaries of a dependency loaded from a `.pionstub` come from its `// @pion-pure` header lines (§6).
  - `L_MAP_KEYS_LENGTH` flags `m.keys().length()` only on a checked `Map[K, V]` with both zero-argument calls resolved to the built-in `Map::keys` and `Array::length`.
    `m.length()` counts entries in O(1) without allocating a key array.
    The `"machine"` edit removes only the first dot through the closing parenthesis of `keys()` when the original tokens after the receiver are exactly `. keys ( ) . length ( )` separated only by optional whitespace, including newlines.
    Intervening comments or grouping tokens leave the diagnostic and fix-it without an edit.
  - `L_BUILTIN_METHOD_SHADOW` (no edit): a `trait` `impl` for a built-in type (`Int`, `Int8`, `Int64`, `UInt`, `UInt64`, `Byte`, `Float`, `Double`, `String`, `Bytes`, etc.) defining a method whose name collides with a built-in method of that type (where direct calls resolve to the built-in while generic `[T : Trait]` calls dispatch to the `impl`);
    pure single-expression forwards to the same-named built-in (`self.<m>(params...)` in parameter order, or `self` for `String::to_string`) are exempt because direct and generic calls are equivalent by construction.
  - Executable `before`/`after` examples for all 17 `L_*` codes live in `docs/diagnostics.md` and are verified by `compiler/src/core/diagnostics_doc_test.pion`.

### 5.7 `pionc check --server [--target <t>] [--locked] [--offline] [--include-tests] [--package <name>] <target>`
- It refuses `--fix`, `--jobs` and `--json` (its replies are always JSON, it checks one request at a time and never edits files) instead of ignoring them (exit `1`, `error: ...` on stderr).
- Long-lived JSON-Lines (NDJSON) checking server for high-frequency agent iteration over a single root package (virtual workspaces require `--package <name>`). Keeps upstream dependencies (`ImportedPkg`s loaded from CAS `.pionsig`/`.pionstub` or source) warm in memory across requests;
  each check request is a **stateless** overlay over the baseline snapshot and never mutates the baseline.
- **Framing & limits**:
  - Reads one UTF-8 JSON line per request from `stdin`, hard-capped at **64 MiB** (`67,108,864` bytes) during reading via compiler-only `runtime/pion_cli.c` (`libpionrt.a` unchanged). An oversized line stops buffering immediately, drains through `\n`/EOF, emits `{"ok":false,"protocol_error":"request exceeds 64 MiB limit","diagnostics":[]}`, and continues to the next frame.
  - Blank/whitespace-only lines are ignored. Clean EOF exits `0`; stdin I/O read errors print to stderr and exit `1`. Each response is written in a single `fwrite` + `'\n'` + single `fflush(stdout)`.
- **Request fields** (strict JSON object;
  duplicate keys anywhere in a request are rejected;
  `"id"`, when present, must be a JSON scalar and is echoed verbatim preserving big-integer spelling;
  unknown fields or mixing `"quit"`/`"reload"` with check fields return `"protocol_error"`):
  - `{"id": ..., "files": {"src/main.pion": "..."}, "removed": ["src/old.pion"], "full_replace": false, "include_tests": false, "include_types": false, "filter_files": ["src/main.pion"]}`:
    - All paths in `files`, `removed`, and `filter_files` must be root-relative `.pion` paths with `/` separators (no `\`, NUL, leading/trailing `/`, empty segments, `.`/`..`, drive prefixes, duplicates, case-insensitive collisions within or across `files`/`removed`/`filter_files` and active paths on all platforms, or `files`/`removed` overlap;
      `removed` paths must exist in the baseline).
    - `filter_files` is 3-state when `include_types: true`: omitted = all root files, `[]` = zero files, `[...]` = only listed root-relative files.
    - Response: `{"id": ..., "ok": bool, "diagnostics": [...], "warnings": [...], "types": [...]}` (`"types"` included iff `include_types: true`, same schema as `query types` `files`;
      `"warnings"` included iff the root package's dependency closure has `W_STD_DUPLICATE` / `W_DUPLICATE_PACKAGE` warnings (§6), same objects as `pionc check` (§5.1), never affecting `ok`).
  - `{"id": ..., "reload": true}`: atomically rebuilds the workspace/upstream/baseline snapshot from disk;
    swaps only on success (`{"id": ..., "ok": <upstream_diags==0>, "reloaded": true, "diagnostics": [...]}`, plus the reloaded graph's `"warnings"` when non-empty), retaining the previous snapshot intact on fatal load failure (`protocol_error`).
  - `{"id": ..., "quit": true}`: emits `{"id": ..., "ok": true, "quit": true}` and exits `0`.
- **Early cut-off** (responses stay byte-identical to a full check of the same sources; a `reload` drops everything below):
  - A check request whose options (`include_tests`, `include_types`, `filter_files`) and active files with their sources equal those of the last answered request, or of the last clean full check, reuses that check's type-checker answer and `types` (the last eight answers are kept);
    its compile-time builtin calls (`include_str`, `include_bytes`, …) are resolved again, reading their files now.
  - Without `include_types`, a request with the active file set of one of the last three full checks that reported nothing, whose changed files parse cleanly and differ from that check's sources only in the bodies of non-generic functions, checks only the changed files (Pass 3 of those files and of every generic declaration, `check_parsed_files_with_imports_selective`), with the other files' mutable-global writes taken from that check.
    A changed file's body edit counts only when its `emit_file_sig_entries` rows (signatures, `#fdep` / `#feff` / `#cdep` rows, the generic-body digest) and its `file_interface_extra` text (imports, re-exports, visibility, `#no_io` / `#verify` flags, default values, constant initializers, tests) are unchanged.
    The package qualifies only when that full check had no compile-time builtin call, no bodied `extern "C" fn`, and no file pairing a thread boundary with a mutable global (`peff_needs_mg_tcset`), as for a selective unit build.
    The selective answer is used only when it reports nothing, records no compile-time builtin call, and leaves every changed file's mutable-global rows (`collect_pkg_mg_peff_per_file`) and its signature rows under the new method resolutions (`emit_file_sig_entries_resolved`: the edges of the constant initialization plan) as they were;
    anything else runs the full check, which alone produces diagnostics.
  - `PION_CHECK_SERVER_TRACE=1` prints one line per check request on stderr: `[check-server] unchanged files=<n> us=<µs>`, `[check-server] selective dirty=<d> files=<n> us=<µs>` or `[check-server] full (<reason>) files=<n> after_us=<µs spent before the full check>`.

### 5.8 `pionc bench [--json] [--release] [--package|-p <name>] [--filter <substr>|--filter=<substr>]... [--allow-empty] [--target <t>] [--iters <N>] [--samples <K>] [--warmup-ms <ms>] [--time-ms <ms>] [--save <path>] [--compare <base.json>] [--profile[=cpu|alloc|rc|all|counters]] [--profile-out <path>] [--sample-rate <N>] [--profile-hz <Hz>] [--retained] [path]`
- Compiles every selected `bench "name" { ... }` block (§3.2) into one bench runner per package (always `--release` codegen, regular `libpionrt.a`, **zero** profiler instrumentation unless `--profile` is given) and measures it.
  `--release` is accepted and changes nothing;
  `--dev` is refused (non-zero exit), since dev-profile timings are not meaningful.
  The result JSON, the `--save` file and the `--compare` JSON carry `"build_profile":"release"` (the `--compare` JSON also `"base_build_profile"`: the baseline's, `null` for a file saved before the field existed);
  text output starts with `build profile: release`.
  Supported on every host target, including `--target wasm32` (run via `node`).
- **Flags**:
  - `--package|-p <name>` selects one workspace member.
  - `--filter <substr>` (or `--filter=<substr>`) selects benches whose name contains `<substr>` as a literal substring (not a regex);
    repeating it selects every bench that matches any of the substrings, as in `pionc test` (§5.3).
    A bare `--filter` with no value is an error.
    When at least one `--filter` is given and no bench matches, `pionc bench` exits non-zero with `0 of <N> benchmarks in <package> matched --filter ...; pass --allow-empty to allow zero matches` (plus a hint that `--filter` is not a regex when a filter contains `|`);
    `--allow-empty` turns that into the empty result (`"benchmarks":[]`, text `no benchmarks matched`) with exit code `0`.
    Without `--filter`, a package with no bench blocks still yields the empty result with exit code `0`.
  - `pionc bench` compiles only the non-`*_test.pion` source files of a package or directory target (§3.2);
    an explicit file target is compiled as given.
    When no bench is discovered and the package or directory target has `*_test.pion` files, the zero-match `--filter` error appends `(<N> *_test.pion file(s) skipped by pionc bench; place bench blocks in non-*_test.pion package files (e.g. *_bench.pion), which compile to 0 bytes in build/run/test)`, and the text-mode empty result prints that sentence to stderr prefixed with `note: `;
    `--json` empty results stay unchanged on stdout with nothing on stderr.
    Under `--profile`, several matches are narrowed to the one whose name equals a `--filter` exactly; otherwise the run fails.
  - `--iters <N>` fixes the iteration count per sample (otherwise auto-calibrated so one sample takes at least `max(10 ms, time_ms / K)`);
    `--samples <K>` sets the number of measured samples (default `7`);
    `--time-ms <ms>` is the total measurement budget used by calibration (default `500`);
    `--warmup-ms <ms>` sets the warmup (default `50`, or `0` when `--iters` is given).
  - **CI and tests MUST pass `--iters 1 --samples 1`** (a smoke run: deterministic, no calibration, no timing assertions).
  - `--save <path>` writes the JSON result to `<path>` (a baseline for a later `--compare`).
  - `--compare <base.json>` compares the current run with a saved baseline (below).
  - `--profile[=...]`, `--profile-out <path>`, `--sample-rate <N>`, `--profile-hz <Hz>`, `--retained`: profile the benches instead of timing them cleanly (below; same semantics as §5.9).
- **Result JSON** (`--json`, and the `--save` file), `schema_version: 1`:
  ```json
  {"schema_version":1,
   "machine_fp":{"target":"amd64_sysv","cpu_count":16,"pionc_id":"..."},
   "benchmarks":[{"name":"parse_small","iters":120000,"samples":7,
     "median_ns":812.4,"min_ns":801.0,"max_ns":845.2,"p95_ns":840.1,"mad_ns":4.3,"cv_pct":1.6,
     "ops_per_sec":1230921.0,"samples_us":[97,98,97,99,97,101,98]}]}
  ```
  - `*_ns` are nanoseconds **per iteration** (median/min/max/95th percentile/median absolute deviation over the `K` samples);
    `cv_pct` is the coefficient of variation;
    `samples_us[]` are the raw per-sample wall times in microseconds for `iters` iterations each.
  - `machine_fp` identifies the measuring environment (`target`, `cpu_count`, `pionc_id`); numbers from different fingerprints are not comparable.
- **`--compare <base.json>`**: reports **every** benchmark (matched by `name`) against the saved baseline:
  ```json
  {"schema_version":1,"incomparable":false,
   "machine_fp":{"target":"amd64_sysv","cpu_count":16,"pionc_id":"..."},
   "comparisons":[{"name":"parse_small","status":"improved","base_median_ns":812.4,"patched_median_ns":640.2,"delta_ns":-172.2,"delta_pct":-21.2},
                  {"name":"new_case","status":"added","base_median_ns":null,"patched_median_ns":95.0,"delta_ns":null,"delta_pct":null}]}
  ```
  - `status` is `improved` when `delta_pct <= -3.0`, `regressed` when `delta_pct >= 3.0`, otherwise `noise`;
    `added` (only in the current run) and `removed` (only in the baseline) carry `null` for the missing side and the deltas.
    `delta_ns` / `delta_pct` are the change of `median_ns`.
  - `incomparable` is `true` when the baseline's `machine_fp` (`target`, `cpu_count` or `pionc_id`) differs from the current one; no verdict should be drawn from such a comparison.
- **`--profile` on benches**: the runner is linked against `libpionrt_prof.a` (Native) or the profiling Wasm runtime and run at a **fixed** iteration count (no calibration);
  the profiler is paused around setup and teardown and resumed strictly around the `bench_loop` iterations, so the profile covers only the timed body (wall/CPU time, alloc/RC counts and `hw_instructions` / `hw_cycles` alike). `--profile=counters` runs the same profiled runner with every sampler and hook off and reports only the window's time and hardware instruction / cycle counts, the least perturbed per-window cost measure the profiler offers.
  The output is the unified profile report of §5.9, printed on stdout (one JSON document with `--json`, text otherwise);
  `--profile-out <path>` additionally writes the full JSON report atomically to `<path>`. Wall times measured under `--profile` include profiler overhead and are never a performance result.
- **Runner protocol** (internal, between `pionc` and the generated runner;
  listed for completeness): `<runner> --list` prints one `<index>\t<name>` line per bench;
  `<runner> --run <index> <iters> [--prof-win]` runs one bench and prints `PION_BENCH_US <microseconds>` for the timed window (`--prof-win` enables the `pion_prof_resume`/`pion_prof_pause` window). Bench bodies are emitted as `$__pion_bench_run_<index>`, timed with `pion_clock_monotonic_us`.

### 5.9 `pionc build|run --profile[=cpu|alloc|rc|all|counters] [--dev] ...`, `pionc run --profile ... [--profile-out <path>] [--sample-rate <N>] [--profile-hz <Hz>] [--retained] [--json]` & `pionc profile summary|diff [--json] ...`
- **`--profile` modes** (`prof_mask`, §4.3): bare `--profile` = `cpu,alloc` (mask `3`);
  `--profile=cpu|alloc|rc|all` or a comma-separated subset (`--profile=cpu,alloc,rc`). `cpu` and `alloc` keep release inline RC, so CPU and allocation numbers reflect production code;
  `rc` compiles with inline RC disabled (`NO_INLINE_RC=1`) so every RC operation is observable.
  `--profile=counters` (alone;
  combined with other modes it adds nothing, the counters are always collected) builds exactly the bare `--profile` binary (same `.o`, link and bench-runner cache entries) and runs it with `PION_PROF_MODES=0`: no `SIGPROF` timer, no alloc/RC hooks, only `wall_ms` / `cpu_ms` and the hardware counters;
  Native only (`E_PROFILE_UNSUPPORTED_TARGET` on `wasm32`).
- `--profile` **implies `--release`** unless `--dev` is given.
  On `pionc run` and `pionc bench`, `--sample-rate <N>`, `--profile-hz <Hz>` (default: a valid `PION_PROF_HZ` from the environment, else `997`;
  clamped to `10..10000`) and `--retained` map to `PION_PROF_SAMPLE_RATE` / `PION_PROF_HZ` / `PION_PROF_RETAINED` (§4.3).
- **Errors** (machine-readable codes):
  - `E_PROFILE_STRIPPED` — `--profile` combined with a symbol-stripping linker flag (`-s`, `-S`, `-x`, `--strip-all`, `-Wl,-x`), passed directly or through `PION_LDFLAGS`.
  - `E_PROFILE_UNSUPPORTED_TARGET` — `--profile` for Windows (`amd64_win`, `arm64_win`), unsupported in this phase.
    Native profiling supports Linux x86_64, Linux ARM64 and macOS ARM64;
    Wasm32 profiles under Node.js.
  - `E_PROFILE_RT_CONFLICT` — `PION_RT_LIB` is set while `--profile` is requested without `PION_RT_PROF_LIB` (an uninstrumented runtime is never linked silently;
    unset `PION_RT_LIB` or set `PION_RT_PROF_LIB`).
  - `E_PROFILE_RT_MISSING` — no prebuilt `libpionrt_prof.a` was found and `runtime/pion_prof.c` is not available to build one.
- **Profile runtime lookup order**: `$PION_RT_PROF_LIB` (and `$PION_RT_CLI_PROF_LIB`) → `<exe_dir>/../lib/libpionrt_prof.a` → `out/libpionrt_prof.a` (or `../out/libpionrt_prof.a`) → an on-demand CAS build from `runtime/pion_prof.c` (§6) → `E_PROFILE_RT_MISSING`.
- **Wasm32**: `cpu` runs the module under `node --cpu-prof` (full stacks, `cpu_stack_mode: "full"`); `alloc`/`rc`/`retained` are recorded by `pion_wasm_rt.mjs` (default stack sample rate `64`).
- **`pionc build --profile[=...]`** links an instrumented binary (`-o <bin>` as usual) and prints no report;
  run it with `PION_PROF_OUT=<file>.pionprof.raw` (plus optional `PION_PROF_MODES`/`PION_PROF_SAMPLE_RATE`/`PION_PROF_RETAINED`, §4.3) and pass the raw file to `pionc profile summary`, which symbolizes it against the executable named on its `BIN` line.
- **`pionc run --profile`**: after the program exits the unified report is printed on **stdout** (one JSON document with `--json`, text otherwise);
  `--profile-out <path>` additionally writes the full JSON report atomically to `<path>` for later `pionc profile summary|diff`. When the profiled program itself prints to stdout, its output and the report share the stream: agents should read the report from `--profile-out <file.json>`.
- **`pionc profile summary <profile> [--top <N>] [--sort <key>] [--bin <path>] [--syms <path>] [--json]`**: `<profile>` is a saved report JSON or a raw `PIONPROF 1` file (symbolized against the executable on its `BIN` line, or `--bin <path>`, plus an optional `syms` sidecar `--syms <path>`). `--top` limits `top_functions[]` (default `20`);
  `--sort` ranks them by `self` (default, self CPU), `cum_cpu`, `alloc_bytes`, `cum_alloc_bytes`, `alloc_count`, `inuse_bytes` or `rc_ops`.
- **`pionc profile diff <base> <patched> [--top <N>] [--min-delta-pct <f>] [--json]`**: compares two reports (below; `--min-delta-pct` defaults to `3.0`).
- **Raw format `PIONPROF 1`** (line-oriented text, identical for Native C and Wasm32 JS):
  ```text
  PIONPROF 1
  META target=<t> modes=<mask> build_modes=<mask> cpu_stack_mode=<pc_only|full> sample_rate=<N> hz=<H> retained=<0|1> wall_us=<u64> cpu_us=<u64> peak_rss_kb=<u64> dropped_cpu=<u64> dropped_alloc=<u64> dropped_rc=<u64> retained_truncated=<0|1> truncated_cpu=<u64> truncated_alloc=<u64> truncated_rc=<u64>
  META reserved_bytes=<u64> peak_reserved_bytes=<u64> backing_alloc_bytes=<u64> backing_alloc_count=<u64> backing_free_bytes=<u64> backing_inuse_bytes=<u64> hw_counters_ok=<0|1> hw_instructions=<u64> hw_cycles=<u64>
  ANCHOR <hex_runtime_addr> pion_prof_anchor
  BIN <executable_path>
  TAG <tag_id> <alloc_count> <alloc_bytes> <free_count> <free_bytes> <inuse_count> <inuse_bytes> <rc_inc> <rc_dec> <rc_atomic_inc> <rc_atomic_dec> <rc_destroy> <rc_immortal>
  TYPE <tag_id> <drop_fn> <alloc_count> <alloc_bytes> <free_count> <free_bytes> <inuse_count> <inuse_bytes>
  CPU_PC <hex_pc> <count>
  SITE <site_id> <alloc|rc_inc|rc_dec> <count> <bytes>
  STACK <alloc|alloc_rt|rc|rc_rt|inuse|backing> <tag_id> <count> <bytes> <frame0>,<frame1>,...
  ```
  - `STACK alloc_rt` / `STACK rc_rt` (Native) are managed allocations / RC operations that carried no compiler site id: performed inside a C runtime helper, or in a build without site attribution (every event of a bare `--profile` / `--profile=alloc` run).
    `STACK alloc` / `STACK rc` carry a site id.
    `top_functions[]` counts both kinds alike, so reports without site attribution are unchanged;
    Wasm32 writes only `alloc` / `rc`. Readers that predate the two kinds count nothing for their lines.
  - `hw_counters_ok` / `hw_instructions` / `hw_cycles`: user-space instructions retired and CPU cycles over the same active window as `wall_us` / `cpu_us` (paused and reset with it, so `--prof-win` counts only `bench_loop`). Linux reads them with `perf_event_open` (`PERF_TYPE_HARDWARE`, `PERF_COUNT_HW_INSTRUCTIONS` / `PERF_COUNT_HW_CPU_CYCLES`, `exclude_kernel` / `exclude_hv`, opened once by `pion_prof_init` on the initial thread with `inherit`, so threads it spawns are added when they exit);
    macOS reads `proc_pid_rusage(RUSAGE_INFO_V4)` `ri_instructions` / `ri_cycles` (whole process). Where they cannot be read (no PMU in a VM or container, `perf_event_paranoid`, seccomp, Windows and other platforms) the runtime silently writes `hw_counters_ok=0 hw_instructions=0 hw_cycles=0` and nothing else changes (no output, exit code unaffected). Raw files without these fields (older runtimes, Wasm32) read as unavailable.
  - Native frames and function-pointer / `PION_FLAG_DROP_OPS` `<drop_fn>` entries are hex PCs, symbolized offline from the executable's ELF64 `.symtab` / Mach-O `LC_SYMTAB` using the load slide `ANCHOR address − symtab address of pion_prof_anchor` (uniform for PIE, non-PIE and Mach-O executables);
    native `PION_FLAG_DROP_MASK` allocations emit `sym:pion_drop_mask_0x<hex>` in `TYPE` lines (rendered as `<Tag> (mask 0x<hex>)` in `by_type[]`). Wasm32 writes `sym:<wasm_function_name>` tokens and has no `ANCHOR`.
  - With `--profile`, Native codegen also caches a symbol sidecar per unit (`raw_sym\tpretty\tkind\tpkg\tfile\tline` per line) used to print exact closure / method / bench names with `file:line` without re-parsing sources;
    a unit whose object a plain build cached without a sidecar is recompiled once.
    The binary's merged `<bin>.syms` starts each unit with a `#unit` line.
    Unit-local symbols (closures `pion_clo_<tag>`, spawn bodies, …) are only unique within their unit (the tag hashes the enclosing function to 32 bits), so two units can define the same name: the report tells such copies apart by address (each unit's code is contiguous, its helpers emitted before its own functions;
    the nearest following symbol owned by one unit names it) and reports each as its own `top_functions[]` row with `raw_sym` `<raw>@<pkg>#<n>` (the `n`-th unit of `pkg`) and that unit's `pkg` / `file:line`.
- **Unified report JSON** (`pionc run|bench --profile --json`, `pionc profile summary --json`), `schema_version: 1`:
  ```json
  {"schema_version":1,"target":"amd64_sysv","modes":3,"build_modes":3,"cpu_stack_mode":"full",
   "rc_partial":false,"sample_rate":1,"effective_cpu_interval_us":1003,"retained":false,"retained_truncated":false,
   "dropped_samples":{"cpu":0,"alloc":0,"rc":0},"truncated_stacks":{"cpu":0,"alloc":0,"rc":0},"observed_cpu_interval_us":1002,"wall_ms":412.7,"cpu_ms":409.9,"hw_instructions":1650000000,"hw_cycles":1520000000,"peak_rss_kb":5320,"total_cpu_samples":409,
   "managed":{"alloc_bytes":0,"alloc_count":0,"free_bytes":0,"free_count":0,"inuse_bytes":0,"inuse_count":0},
   "backing":{"alloc_bytes":0,"alloc_count":0,"free_bytes":0,"inuse_bytes":0},
   "allocator":{"reserved_bytes":0,"peak_reserved_bytes":0},
   "rc":{"inc":0,"dec":0,"atomic_inc":0,"atomic_dec":0,"destroy":0,"immortal":0},
   "by_type_tag":[{"tag_id":1,"tag_name":"String","alloc_count":0,"alloc_bytes":0,"free_count":0,"free_bytes":0,"inuse_count":0,"inuse_bytes":0,
                   "rc_inc":0,"rc_dec":0,"rc_atomic_inc":0,"rc_atomic_dec":0,"rc_destroy":0,"rc_immortal":0}],
   "by_type":[{"tag_id":4,"tag_name":"Struct","drop_fn_raw":"...","type_name":"Struct json::Node","alloc_count":0,"alloc_bytes":0,
               "free_count":0,"free_bytes":0,"inuse_count":0,"inuse_bytes":0}],
   "top_functions":[{"raw_sym":"...","name":"json::parse_value","category":"user","pkg":"json","file":"src/parse.pion","line":42,
                     "self_cpu_samples":120,"self_cpu_pct":29.3,"cum_cpu_pct":64.1,"self_alloc_bytes":0,"cum_alloc_bytes":0,
                     "alloc_count":0,"inuse_bytes":0,"rc_ops":0}],
   "backing_top_sites":[{"name":"json::parse_array","file":"src/parse.pion","line":88,"bytes":307200,"count":12,"share_pct":75.0}],
   "dropped_sites":0,"alloc_attributed_pct":80.0,"rc_attributed_pct":80.0,
   "alloc_reasons":[{"reason":"alloc:val_struct","count":100,"bytes":4800,"share_pct":60.0},{"reason":"alloc:runtime_internal","count":50,"bytes":1600,"share_pct":20.0}],
   "rc_reasons":[{"reason":"rc:arr_elem","count":300,"share_pct":60.0},{"reason":"rc:runtime_internal","count":100,"share_pct":20.0}],
   "top_alloc_sites":[{"site_id":"1001","fn":"app::hot","reason":"alloc:val_struct","pkg":"app","file":"src/hot.pion","line":14,"count":100,"bytes":4800,"share_pct":60.0}],
   "top_rc_sites":[{"site_id":"2001","fn":"app::hot","reason":"rc:arr_elem","pkg":"app","file":"src/hot.pion","line":22,"count":300,"share_pct":60.0}],
   "runtime_alloc_top_sites":[{"fn":"app::hot","helper":"pion_str_concat","tag_name":"String","pkg":"app","file":"src/hot.pion","line":10,"count":30,"bytes":960,"share_pct":12.0}],
   "runtime_rc_top_sites":[{"fn":"app::hot","helper":"pion_arr_push","tag_name":"String","pkg":"app","file":"src/hot.pion","line":10,"count":60,"share_pct":12.0}],
   "hints":[{"code":"H_STRING_ALLOC_STORM","severity":"high","target":"String","message":"...",
             "evidence":{"metric":"string_alloc_share_pct","value":71.2,"threshold":45.0,"samples":52000},
             "suggested_cmd":"pionc profile summary --sort alloc_bytes <profile.json>"}]}
  ```
  - Honesty fields: `modes` (requested) vs `build_modes` (compiled);
    `rc_partial: true` when `rc` was requested but the binary inlines RC (RC counts are then incomplete);
    `cpu_stack_mode` (`"pc_only"` ⇒ `cum_cpu_pct` is `null`: CPU sampling off or the native stack table overflowed);
    `sample_rate` (stack sampling only — domain and per-tag totals are exact);
    `effective_cpu_interval_us` (`1000000 / hz`, the period asked for) vs `observed_cpu_interval_us` (`cpu_us / total_cpu_samples` on Native, the period the OS delivered;
    `0` without native CPU samples);
    `dropped_samples` (table overflow);
    `truncated_stacks` (samples whose stack was deeper than 128 frames: their outermost callers miss those samples in `cum_*`);
    `retained_truncated`;
    `hw_instructions` / `hw_cycles` are integers only when the hardware counters were read (`hw_counters_ok=1`) and `null` otherwise — never a `0` standing in for "unavailable" (text summary: `hw_counters=n/a`).
  - The four memory domains never overlap: `managed` (RC objects), `backing` (raw buffers behind arrays, maps, strings and string builders), `allocator` (OS memory reserved by the allocator), `rc` (operation counts). `by_type_tag[]` splits `managed` + RC counts by runtime type tag (`String`, `Bytes`, `Array`, `Struct`, `Enum`, `Closure`, `Map`, `Channel`, `Mutex`, `Atomic`, `StrBuf`, `Scope`, `World`, else `Tag(<n>)`);
    `by_type[]` further splits by `(tag_id, drop function)`, naming concrete user types (`type_name`, e.g. `Struct json::Node`;
    `Struct (no-drop)` / `Enum (no-drop)` for types without a drop function).
  - `top_functions[].category` is one of `user`, `runtime_mem`, `runtime_rc`, `runtime_std`, `external`. In release builds inline RC is attributed to the calling user function.
    A user `extern "C"` export with a body is `user` whatever its C name: its `extern` row in `<bin>.syms` outranks a runtime-prefixed name such as `= "pion_box2"`.
  - `backing_top_sites[]` (backward-compatible optional field when reading older reports) aggregates `STACK backing` stacks hitting container growth functions (`pion_arr_grow` / `pion_arr_push_flat_grow` / `pion_map_grow` / `pion_strbuf_grow`), attributing each stack to its first `category == "user"` frame (or the top frame when no user frame is present;
    `file:line` is that function's definition line from the symbol table), keeping the top 5 sites sorted by `bytes` descending with `share_pct` relative to total container-grow backing bytes (`bytes` and `count` reflect sampled `STACK backing` events when `sample_rate > 1`, while `share_pct` is scale-invariant). `pionc profile summary` prints them under `Top Backing Grow Sites:` (`file:line name — X KB (Y%, N calls)`).
  - `alloc_reasons[]`, `rc_reasons[]`, `top_alloc_sites[]`, `top_rc_sites[]`, `alloc_attributed_pct`, `rc_attributed_pct`, and `dropped_sites` (backward-compatible optional fields when reading older reports;
    active on Native when `(prof_mask & 4) != 0`, i.e. `--profile=rc` / `--profile=all` / `--profile=alloc,rc`) attribute surviving compiler-emitted `pion_alloc*` and `pion_rc_{inc,dec}` calls after `cleanup_native_rc_ssa` (preserving static pair cancellation and immortal/NULL RC elimination) to codegen reasons (`alloc:val_struct`, `alloc:struct`, `alloc:scalar_tuple`, `alloc:tuple`, `alloc:flat_unbox`, `alloc:closure_env`, `alloc:option`, `alloc:result`, `alloc:enum`, `alloc:mut_cell`, `alloc:view`, `alloc:dyn_trait`;
    `rc:scope_drop`, `rc:arr_elem`, `rc:field`, `rc:call_arg`, `rc:closure_cap`, `rc:local_read`, `rc:other`) via profile-only `libpionrt_prof.a` wrappers (`pion_prof_*_site`, 63-bit FNV-1a site IDs, 16,384-slot lock-free table with 64-step bounded probe and `dropped_sites` overflow counter) and `#site:<id>\t<fn_sym>\t<reason>\t<pkg>\t<file>\t<line>` rows in `<bin>.syms`. Attribution covers compiler-emitted user/codegen sites;
    allocations and RC calls performed inside C runtime helpers (`pion_arr_push`, `pion_str_concat`, recursive drop cascades, etc.) are explicitly accounted for as residual `alloc:runtime_internal` / `rc:runtime_internal` rows against total managed allocation bytes and total RC operations (`inc + dec + atomic_inc + atomic_dec`), with user-site coverage reported in `alloc_attributed_pct` and `rc_attributed_pct`. Normal builds, bare `--profile` (`cpu,alloc`), `--profile=cpu`, and `--profile=alloc` never emit site tags or wrappers (byte-identical `.ssa`/`.o` and `+0 B` `libpionrt.a`).
  - Site attribution counts as on when the raw file has `SITE` lines or, on Native, when the binary was built with `rc` (`build_modes & 4`, so it carries the site wrappers), even if its window saw only runtime-internal events (no `SITE` line: then `alloc:runtime_internal` / `rc:runtime_internal` are 100%).
    Wasm32 and builds without `rc` (bare `--profile`, `--profile=alloc`) never emit the residual rows or the split below.
  - `runtime_alloc_top_sites[]` / `runtime_rc_top_sites[]` (backward-compatible optional fields, empty when reading older reports;
    filled only with site attribution on, the same runs as `alloc_reasons[]`) split `alloc:runtime_internal` / `rc:runtime_internal` by who caused them, from the `STACK alloc_rt` / `STACK rc_rt` stacks.
    Each row is keyed by `(fn, helper, tag_name)`: `fn` is the first `category == "user"` frame (the top frame when there is none), with its `pkg` / `file` / `line` (definition line), told apart by raw symbol so two functions with the same pretty name stay two rows;
    `helper` is the frame nearest below that user frame that is neither unresolved / foreign (`[external]`, libc;
    runtime C functions named `pion_*` still count) nor allocator / RC / profiler glue (`pion_alloc*`, `pion_slab_*`, `pion_med_*`, `pion_rc_inc*`, `pion_rc_dec*`, `pion_prof_*`, any leading `_`), e.g. `pion_str_concat`, `pion_arr_new`, `pion_map_new` or `drop(app::Node)`;
    with no user frame, the first non-glue frame from the top;
    when only glue lies in between, the type tag name.
    `share_pct` is relative to total managed alloc bytes (RC: total RC ops), like `alloc_reasons[]`;
    with `sample_rate > 1` it is the row's part of the sampled runtime stacks times the `*:runtime_internal` share, so it does not depend on the sample rate, while `count` / `bytes` stay the sampled values.
    Alloc rows are sorted by `bytes` (then `count`, `fn`, `helper`), RC rows by `count` (RC rows have no `bytes`), top 16 each.
    `pionc profile summary` prints them under `Top Runtime Internal Alloc Sites:` (`file:line fn -> helper [Tag]  bytes=B (P%)  count=N`) and `Top Runtime Internal RC Sites:` (`... ops=N (P%)`).
- **`hints[]`** — every hint has `{code, severity, target, message, evidence: {metric, value, threshold, samples}, suggested_cmd}`; all thresholds are hard gates to keep noise out:
  | `code` | Emitted when | `evidence.metric` |
  |---|---|---|
  | `H_LOW_SAMPLES` (`info`) | `target: "cpu"`: CPU mode on and `total_cpu_samples < 100` (suppresses `H_HIGH_RUNTIME_MEM_CALLS`); `target: "alloc"`: alloc mode on and `managed.alloc_count < 1000` (suppresses `H_STRING_ALLOC_STORM`) | `cpu_samples` / `alloc_count` |
  | `H_HIGH_RUNTIME_MEM_CALLS` | `total_cpu_samples >= 100` and self CPU share of `runtime_mem` functions `>= 20.0%` (a runtime-call share; inline RC counts toward user functions) | `runtime_mem_cpu_pct` |
  | `H_STRING_ALLOC_STORM` | (`managed.alloc_bytes >= 1048576` or `managed.alloc_count >= 10000`) and `String` share of managed alloc bytes (of counts when bytes are 0) `>= 45.0%` | `string_alloc_share_pct` |
  | `H_CONTAINER_GROW_CHURN` | backing bytes allocated under `pion_arr_grow` / `pion_arr_push_flat_grow` / `pion_map_grow` / `pion_strbuf_grow` `>= 262144` and `>= 30.0%` of `backing.alloc_bytes` (`message` includes the hottest site from `backing_top_sites[]` when present) | `container_grow_backing_pct` |
  | `H_HIGH_RC_TRAFFIC` | `rc_total = inc + dec + atomic_inc + atomic_dec + destroy >= 100000` and one function accounts for `>= 25.0%` of it (`target` = that function) | `top_fn_rc_share_pct` |
  | `H_HIGH_ALLOCATOR_OVERHEAD` | `allocator.peak_reserved_bytes >= 4194304`, live bytes (`managed.inuse_bytes + backing.inuse_bytes`) `> 0`, and `peak_reserved_bytes >= 2 ×` live bytes | `peak_reserved_to_inuse_ratio` |
- **Diff JSON** (`pionc profile diff --json`): `{"schema_version":1,"target":"...","summary":{"wall_ms":D,"hw_instructions":D|null,"hw_cycles":D|null,"peak_rss_kb":D,"managed_alloc_bytes":D,"managed_alloc_count":D,"managed_inuse_bytes":D,"backing_alloc_bytes":D,"peak_reserved_bytes":D,"rc_total":D},"improved":[F],"regressed":[F],"new":[F],"gone":[F]}` where `D = {"base","patched","delta","delta_pct"}` (`hw_instructions` / `hw_cycles` are `null`,
  `n/a` in text, unless both reports measured them) and `F = {"raw_sym","name","category","status","base_self_cpu_pct","patched_self_cpu_pct","delta_cpu_pct","base_alloc_bytes","patched_alloc_bytes","delta_alloc_bytes","delta_alloc_pct","base_rc_ops","patched_rc_ops","delta_rc_ops"}`. A function counts as improved/regressed only when its CPU-share change (else its relative alloc change) reaches `--min-delta-pct`. Use `diff` to confirm *where* a change moved cost;
  confirm *how much faster* only with a clean `pionc bench --compare`.

### 5.10 AOT Script Mode (`pionc run -e '<code>'`, `pionc run -`, & Shebang)
- **`pionc run -e '<code>'` / `pionc run --eval '<code>'` / `pionc run -` (stdin)**: compiles and runs inline Pion code or stdin through the standard QBE + global CAS pipeline (zero interpreter, zero worktree temporary files;
  works with `--release`, `--target wasm32`, and `--profile`, and hits the global CAS on repeated runs). Arguments after `-e <code>` or `-` (with or without `--`) are passed directly to the script via `world_args(world)`. `-e` / `-` cannot be combined with `--package`. `pionc run -` reads stdin up to EOF (capped at 64 MiB, rejecting NUL bytes) so the executed program observes EOF on stdin;
  `pionc run -e` leaves stdin untouched for the program.
- **Auto-wrapping**: when a `-e` or `-` snippet does not declare a top-level `fn main`, `pionc` hoists any leading top-level declarations (`#![...]`, `#attr`, `import`, `struct`, `enum`, `trait`, `impl`, `extern`, named `fn`) above a synthesized `fn main(world : World) -> Unit { ... }` (keeping any line-1 `#!` shebang at byte 0, keeping `world : World` in scope, and preserving exact 1-based diagnostic line numbers;
  on the first wrapped body line, column numbers are offset by the 33-character `fn main(world : World) -> Unit { ` wrapper prefix, while subsequent lines keep exact line and column;
  snippets that interleave item declarations after executable statements should declare `fn main` explicitly). If the trailing expression has type `String` or implements `.to_string()`, `pionc` auto-prints it via `io_println(world, ...)`;
  other non-`Unit` trailing values (such as `Array`, `Option`, or `Map` without `.to_string()`) evaluate and are discarded unless printed explicitly.
  On compile errors, diagnostics are reported from the plain `fn main` wrapper without leaking internal wrapper names.
- **Executable scripts**: combining `#!/usr/bin/env -S pionc run` on line 1 with `chmod +x script.pion` runs `./script.pion args...` directly through the global CAS.

### 5.11 `pionc docs [<topic> [<heading>] | <symbol> | search <words...>] [--topic <t>] [--search <q>] [--limit <n>] [--json]`

A self-contained, offline quick reference for agents writing Pion, compiled into `pionc` itself (`libpionrt.a` and user binaries `+0 B`). It is unrelated to `pionc doc` (§5.4), which documents the user's packages.
- **Data**: `compiler/src/cli/docs_index.pion`, generated by `python3 scripts/gen-docs-index.py` from `docs/pionc-docs.md` (curated topics), `docs/diagnostics.md` (first paragraph of each code) and `check_method_call` / `check_int_bitop_method` / `is_world_builtin` in `compiler/src/core/types.pion` (built-in method and `World` builtin lists), the `world-builtins` entry of `docs/pionc-docs.md` (one `name(params) -> Ret | description` line per `World` builtin, expanded to one entry each, its return type checked against `check_world_builtin_call`), and for each `std/<pkg>` the first sentence of its §7 item (continuation lines indented under the item belong to it) and every `pub` name in its non-test sources;
  a `cli` entry's usage line is taken from `drv_usage_text()` at run time, and the generator checks that every usage line belongs to exactly one `cli` entry.
  `--check` fails when the module is stale, when a diagnostic code the compiler emits (a `"E_*"` / `"L_*"` literal outside `*_test.pion`) is undocumented or a documented one is no longer emitted, when an entry names an unknown `§` section, diagnostic code or built-in `Type::method`, when a `World` builtin has no signature or a wrong return type, when a std package has no §7 item (or §7 names a missing one), or when the index text is over its caps, which are set by where the text comes from: 45,000 bytes for the hand-written topics (every topic but `std`, `World` built-in signatures included) and 12,000 bytes for the `std` topic the generator scans from §7 and the packages' sources.
- **Topics**: `syntax`, `types`, `verify`, `builtins`, `errors`, `cli`, `world`, `std` (generated: one entry per standard-library package, body `exports: <pub names>`). Each entry has a `key`, `aliases`, an optional `spec` section, a `title` and a `body`.
- **Lookup**: no arguments (or `--json` only) lists the topics;
  `<topic> [<heading>...]` lists that topic's entries, keeping those whose key, aliases and title contain every heading word (ASCII case-insensitive);
  any other `<symbol>` is matched exactly against keys and aliases (case-sensitive first, then ASCII case-insensitive), and `Type::method` (`Array::push`) resolves to the `builtins` entry of `Type` when the type checker lists that method;
  when nothing matches (and `--topic` is absent or `std`), `<pkg>::<name>` or a bare `<name>` exported by a std package returns one entry per such package, key `<pkg>::<name>`, whose body is the `pionc doc` (§5.4) line of every declaration of `<name>` (a function, a type, or a `<name>::` method) read at run time from the toolchain's `std` directory (found as `pionc doc` finds it: `$PION_SRC/std`, then `share/pion/std` or `std` beside the executable's parent), or `signatures: unavailable (...)` when there is none;
  `search <words...>` or `--search "<words>"` keeps the entries whose topic, key, aliases, title and body contain every word (ASCII case-insensitive AND), key/alias/title hits first.
  `--topic <t>` restricts a symbol or search lookup to one topic.
  `--limit <n>` caps the entries returned (search default 30);
  `n <= 0`, a non-number, an unknown topic for `--topic` or an unknown option is `E_INVALID_ARGS`.
- **Output**: text, or with `--json` one object: a listing is `{"ok":true,"mode":"list","bytes":N,"entries":N,"examples":[...],"topics":[{"name","title","entries"}]}` (`bytes` is the index text size);
  a lookup is `{"ok":true,"mode":"topic|symbol|search","query":"...","topic":"...","total":N,"count":N,"truncated":false,"entries":[{"topic","key","aliases":[...],"spec","title","body"}]}` (`spec` is `""` when absent, `total` counts matches before `--limit`). Nothing found exits `1` with `{"ok":false,"code":"E_DOCS_NOT_FOUND","error":"...","query":"...","suggestions":["topic/key",...],"topics":[...]}` (text mode: `error[E_DOCS_NOT_FOUND]: ...` plus suggestions on stderr). Arguments are split at spaces and empty words are dropped, so `pionc docs "search verify float"` equals `pionc docs search verify float`;
  arguments that are all blank are a miss with no suggestions.
  A leading `search` word starts a search unless it is the only word under `--topic` (`pionc docs --topic cli search` looks up the symbol `search`);
  `--search` words are added after the positional ones.

---

## 6. Global Content-Addressed Cache (CAS) & `pion.toml` Contract

- **Package Manifest (`pion.toml`)**:
  ```toml
  [package]
  name = "app"
  version = "0.1.0"

  [dependencies]
  math = { path = "../math" }
  regex = { git = "https://example.com/pion-std.git", tag = "v0.3.0", subdir = "std/regex" }
  # exactly one of tag = / rev = / branch = (none: the remote HEAD); subdir is optional
  os = { std = true }           # the standard library shipped with pionc (`pionc add --std os`)
  sjson = { package = "json", std = true }

  mylib = { git = "https://example.com/mylib.git", tag = "v1", version = "1.0.0", registry = "https://example.com/index.git" }
  # written by `pionc add` from a registry: `registry` and the index `version` let `pionc update` re-read it

  [dev-dependencies]            # same syntax as [dependencies] (path / git / registry / std / { workspace = true }); `pionc add --dev`
  replay_fixtures = { path = "../fixtures" }  # importable only from *_test.pion; never built into `pionc build`/`run` output

  [test]
  build_bin = true              # `pionc test` builds this package's executable first; tests find it in $PION_TEST_BIN (§5.3)

  [link]
  libs = ["sqlite3"]            # or: lib = "sqlite3" (de-duplicated, first-seen order)
  frameworks = []               # or: framework = "..." (macOS only; ignored on Linux)
  search_paths = ["./lib"]      # or: search_path = "..." (-L<path>, relative to package dir)
  rpaths = ["@executable_path/../lib"] # or: rpath = "..." (-Wl,-rpath,<path>; `/`, `@`, `$` kept verbatim)
  objects = ["vendor/libfoo.a"] # or: object = "..." (precompiled .a/.o/.dylib/.so; relative to package dir)
  flags = []                    # extra linker flags (order-preserving, not de-duplicated)
  c_sources = ["csrc/shim.cc"]  # or: c_source = "..." (compiled to CAS obj/cstub_<key>.o)
  cc_flags = ["-O2", "-Iinc"]   # C/C++/ObjC compiler flags (order-preserving; relative `-I<path>` resolved to package dir)

  [link.macos]                  # merged after [link] when target OS is macOS (`arm64_apple`, `amd64_apple`)
  frameworks = [
    "Cocoa",
    "Metal",
  ]

  [link.linux]                  # merged after [link] when target OS is Linux (`amd64_sysv`, `arm64`, `rv64`)
  libs = ["freetype", "fontconfig"]

  [link.ios]                    # optional; merged after [link] for `ios_arm64`, `ios_sim_arm64`
  frameworks = ["UIKit", "Metal"]

  [link.android]                # optional; merged after [link] for `android_arm64`, `android_x64`
  libs = ["log", "android"]

  [link.windows]                # optional; merged after [link] for `amd64_win` / `arm64_win`
  libs = ["bcrypt"]
  rc_sources = ["assets/app.rc"] # or: rc_source = "..." (Windows .rc compiled to CAS obj/rc_<key>.res via llvm-rc/windres)

  [link.amd64_win]              # optional target-specific table; merged after `[link.<os>]` for any exact `--target`
  objects = ["vendor/x64/libfoo.lib"]  # accepts all 12 exact targets (`arm64_apple`, `amd64_apple`, `amd64_sysv`, `amd64_win`, `arm64_win`, `arm64`, `rv64`, `ios_arm64`, `ios_sim_arm64`, `android_arm64`, `android_x64`, `wasm32`)

  [link.arm64_win]
  objects = ["vendor/arm64/libfoo.lib"]

  [link.wasm]                   # optional; placeholder for `wasm32` (same for `[link.wasm32]` / `[link.test.wasm32]`, which do not invoke a native linker)
  flags = []

  [link.test]                   # optional; merged after `[link]` + `[link.<os>]` + `[link.<target>]` ONLY when testing THIS package (`pionc test`)
  c_sources = ["native/test_shim.c"]  # compiled with `[link]`+`[link.<os>]`+`[link.<target>]`+`[link.test]`+`[link.test.<os>]`+`[link.test.<target>]` `cc_flags` (production `[link]` c_sources keep unchanged CAS keys)
  libs = ["sqlite3"]            # ignored by `pionc build`/`run`/`bench` and never propagated to downstream packages' tests

  [link.test.linux]             # optional OS-specific test-only link table (also `.macos`, `.ios`, `.android`, `.windows`, `.wasm`)
  libs = ["dl"]

  [link.test.arm64_win]         # optional target-specific test-only link table (merged after `[link.test.<os>]` for any of the 12 exact targets)
  objects = ["vendor/arm64/libmock.lib"]

  [link.dep.sqlite]             # optional; extra `cc_flags` for the `c_sources` of dependency `sqlite` (also `[link.dep.<pkg>.<os>]` / `[link.dep.<pkg>.<target>]`)
  cc_flags = ["-DPION_SQLITE_EXTERNAL"]  # only key allowed (`cc_flag = "..."` for one); relative `-I<path>` resolved to THIS package's dir

  [registry]
  url = "https://example.com/pion-index.git"   # registry for `pionc add <name>` / `pionc search` (a local path is relative to this pion.toml)

  [verify]
  enabled = true                # every fn / method / impl method is #verify unless #verify_opaque (default false)

  [no_io]                       # alias: [render_thread]
  enabled = true                # every fn / method / impl method of the production sources is #no_io (default false)

  [targets]
  "src/platform_native.pion" = ["native"]
  "src/platform_wasm.pion" = ["wasm32"]
  "src/platform_unix.pion" = ["unix"]
  ```
  - `[targets]` declares file-level conditional compilation rules mapping normalized relative file paths (`\` → `/`, leading `./` stripped;
    empty paths, absolute paths, and `..` segments are rejected) to a non-empty array of target predicates with **OR** semantics.
    Allowed predicates are the 12 exact targets (`arm64_apple`, `amd64_apple`, `amd64_sysv`, `amd64_win`, `arm64_win`, `arm64`, `rv64`, `ios_arm64`, `ios_sim_arm64`, `android_arm64`, `android_x64`, `wasm32`) plus group/OS predicates: `native` (the 11 non-`wasm32` targets), `wasm` (`wasm32`), `macos` (`arm64_apple|amd64_apple`), `linux` (`amd64_sysv|arm64|rv64`), `windows` (`amd64_win|arm64_win`), `ios` (`ios_arm64|ios_sim_arm64`), `android` (`android_arm64|android_x64`), and `unix` (`macos|linux|ios|android`). Empty arrays `[]`, unknown predicates, or listed files missing on disk are manifest/load errors.
    Unlisted files are active on all targets.
    Filtering runs against the exact requested target (before QBE architecture mapping, so `android_x64` never matches `linux`) for both source and `*_test.pion` files (with dependency packages evaluated against the consumer's active target) prior to parsing, `.pionsig`/`.pionstub`, SSA/Wasm codegen, and CAS keying;
    `pionc fmt` continues to format all `.pion` files.
  - `[dev-dependencies]` (Cargo-style test-only dependencies) accepts exactly the `[dependencies]` entry syntax, including `package = "..."` renaming and `{ workspace = true }` inheritance from `[workspace.dependencies]`;
    a name declared in both tables, or twice in `[dev-dependencies]`, is a manifest error with the line number.
    Semantics:
    - **Loaded only for the packages whose tests are compiled**: `pionc test` and `pionc lint` resolve the `[dev-dependencies]` of their roots (every member of a workspace root — and a hybrid root itself —, the explicit package roots, or the single root package);
      `pionc test --deps` and `pionc test --package <p>` those of every local (non-git) package reachable through production edges.
      Dev edges are resolved after the whole production graph, so a package reached only through another package's dev edge is *test-only*: its own `[dev-dependencies]` are never resolved and `--deps` never tests it.
      The `[dev-dependencies]` of git packages are never resolved.
    - **Never transitive**: a dev edge is stored apart from the package node's production edges (`PkgNodeInput.dev_deps` / `dev_dep_aliases`, never in `deps`), so every transitive closure, interface (`.pionsig` / `.pionstub`) CAS key, object and downstream import is the production one.
      Only the package's own test compilation adds its dev edges: it imports and links its production closure plus each dev-dependency and that dependency's production closure.
      Testing `m2 -> m1` never imports or links `m1`'s dev-dependencies into `m2`'s tests.
      Test and lint graphs are topologically ordered with dev edges included, so a dev-dependency that (transitively) depends on the package under test is `E_IMPORT_CYCLE`.
    - **Never part of production**: `pionc build`, `run`, `check`, `bench`, `doc`, `query`, `extract-lean` and Wasm builds do not read, fetch, type-check, compile or link `[dev-dependencies]` (a missing dev-dependency directory or unreachable git URL does not affect them), so their CAS keys and outputs are identical to a manifest without the table.
      The exceptions are `pionc check --include-tests` and `pionc query analyze --include-tests`, which load them for the test view of each local package only (§5.2).
    - **Visibility**: in the test compilation a dev edge's alias is `dev:<name>` (`manifest_dev_dep_alias`;
      never a valid dependency name), which the type checker resolves as `<name>` for `*_test.pion` files only: `import "<name>"` from any other file is `E_DEV_DEPENDENCY_IMPORT`, and fix-its never suggest a dev alias for a production file.
      Because import aliases are package-wide, a package with `[dev-dependencies]` also re-checks its production files alone against its production imports during `pionc test` / `pionc lint` (on a `testmeta` miss), so a production file reaching a dev-dependency by an alias a test file imported, or by importing a package only a dev-dependency depends on, fails exactly as under `pionc build` (`E_UNKNOWN_PACKAGE` / unknown symbol). Under production commands every such use is `E_UNKNOWN_PACKAGE`.
    - **`pion.lock`**: git dev-dependencies are pinned in the same `pion.lock` as every other git dependency.
      `pionc fetch`, `add`, `update` and `remove` resolve the dev-dependencies of every production-reachable local package, so the lock is complete for a later `pionc test --locked --offline`. A load that skips such a package's declared `[dev-dependencies]` (production commands, `pionc test` without `--deps`) keeps the existing lock entries it did not resolve instead of pruning them, so `build --locked` accepts a lock that also pins dev-dependencies and never rewrites it.
      Under `--locked`, a load that resolves dev-dependencies (`pionc test`, `lint`, `check --include-tests`, `fetch`) reports an unlocked dependency or an out-of-date `pion.lock` with the hint to refresh it by `pionc fetch` or `pionc check --include-tests` without `--locked`, since a production command never locks dev-dependencies.
  - `[verify]` accepts only `enabled = true|false` (other keys / values are rejected with the line number). The driver lowers `enabled = true` by appending the file-level attribute `#![verify]` after the last line of each of the package's sources (no line / column shift;
    the switch is thereby part of every source-content CAS key), so the marks also reach `.pionsig` / `.pionstub` and downstream `#verify` callers.
  - `[test]` accepts only `build_bin = true|false` (default `false`;
    other keys or values are rejected with the line number);
    in a virtual workspace root (no `[package]`) it is an error, like `[no_io]` (each member declares its own). `build_bin = true` makes `pionc test` build the package's executable first and export its path to the tests (`PION_TEST_BIN`, §5.3). It changes no test binary and no CAS key (the executable has its own `bin/` key, as for `pionc build`).
  - `[no_io]` (and its exact alias `[render_thread]`, which sets the same switch) accepts only `enabled = true|false` (other keys / values are rejected with the line number);
    declaring the table twice, or both `[no_io]` and `[render_thread]`, is an error, and so is declaring it in a virtual workspace root (no `[package]`), where it would apply to no package (each member declares its own). The driver lowers `enabled = true` exactly like `[verify]`, appending `#![no_io]` after the last line of each production source (after any `#![verify]`;
    no line / column shift;
    part of every source-content CAS key), so every top-level `fn`, inherent method, `impl` method, bodied `extern "C" fn` and top-level `let` initializer — with its nested closures — is checked as `#no_io` (`E_NO_IO_VIOLATION`);
    `pionc check --server` applies the root package's `[verify]` / `[no_io]` switches to its production `files` overlays the same way.
    It applies to `pionc check`, `build`, `run`, `test`, `bench`, `lint`, `query`, `doc` and every other command that loads the package graph, for the package's production sources only: `*_test.pion` files are appended unmodified (like with `[verify]`), so tests may still use `World`. A package whose sources need `World` (`pub fn main(world : World)`, worker threads) keeps those in a separate package without the switch.
    `pionc lint` measures and edits the on-disk text with both suffixes stripped.
  - **Multi-Package Workspaces (`[workspace]` & `[workspace.dependencies]`)**:
    - A root `pion.toml` may declare `[workspace]` with `members = ["packages/*", "cmd/*"]` (exact paths or single-segment wildcards, multiline arrays and singular `member` supported;
      unknown keys rejected with line number), optional Cargo-style `default-members = [...]`, and `[workspace.dependencies]` (same `path` / `git`+`tag|rev|branch|subdir` / `registry` / `std` syntax;
      `workspace = true` forbidden inside `[workspace.dependencies]`).
    - When `[workspace].default-members` is declared, it accepts relative in-workspace paths, single-segment wildcards (`packages/*`), or `"."` (for hybrid roots).
      Duplicate `default-members` keys, non-array values, an empty array `[]`, empty entries, non-string elements, absolute or `..` paths, any expanded path without `pion.toml` or outside `[workspace].members`, or any wildcard entry matching zero members all fail closed with an explicit error (validated on every workspace load, including `--workspace` and `-p`).
      Default workspace-root invocations of `test`, `check`, and `lint` (without `-p` / `--package` or `--workspace`) load and operate only on `default-members` and their transitive dependencies while preserving non-default members' existing `pion.lock` entries (`--locked` / `--offline` safe), and `build` / `run` without `-p` searches for the unique `fn main` within `default-members` (including hybrid roots whose `default-members` explicitly omits `"."`).
      Passing `--workspace` to `test`, `check`, or `lint` elevates from any member subdirectory to the enclosing workspace root and covers all `[workspace].members` (failing closed on standalone packages without an enclosing `[workspace]`).
      Enclosing workspace discovery, Tier-1 pin collection, explicit `-p` / `--package` lookups, `fmt`, and `cache gc --locks` always resolve against the full `[workspace].members` set.
    - Both **virtual roots** (`[workspace]` without `[package]`) and **hybrid roots** (`[package]` + `[workspace]`) are supported; hybrid roots include themselves as a member.
    - Member packages inherit dependencies via `foo = { workspace = true }` in `[dependencies]` (combining `workspace = true` with `path`/`git`/`registry` is an error with line number). `pionc` walks up to 16 parent directories from any member package (checking literal ancestors first,
      then canonical physical ancestors) to discover the nearest enclosing `[workspace]` whose declared `members` (or hybrid root itself) includes that package's canonical physical directory — packages not listed in `members` stay standalone — rewrites inherited `path` dependencies relative to the workspace root,
      and shares a single `<ws_root>/pion.lock`. Inheritance is resolved per package: `{ workspace = true }` in an external `path`/`git` dependency resolves against the nearest `[workspace]` that declares *that* dependency package as a member (never the consuming root's workspace),
      is never redirected onto a same-named root pin, and is an error when no workspace declares it.
    - From a workspace root (explicit path or default `"."`), `check [--fix]`, `test [--package|-p <name>]`, `fmt [--check]`, `doc`, `query defs|sig|callers|deps|analyze`, and `fetch` operate across all workspace members;
      `build` and `run` accept `--package <name>` / `-p <name>` (and on a virtual root without `--package`, auto-select the unique member defining `fn main` or report available members).
  - **Multiline arrays**: any `key = [ ... ]` value in `pion.toml` may span multiple lines (with `#` comments and optional trailing commas). Unknown `[link.*]` / `[link.test.*]` section names and unknown keys in `[link]` / `[link.<os>]` / `[link.<target>]` / `[link.test]` / `[link.test.<os>]` / `[link.test.<target>]` (OS names `macos`, `linux`, `ios`, `android`, `windows`, `wasm`;
    exact target names matching `[targets]`: `arm64_apple`, `amd64_apple`, `amd64_sysv`, `amd64_win`, `arm64_win`, `arm64`, `rv64`, `ios_arm64`, `ios_sim_arm64`, `android_arm64`, `android_x64`, `wasm32` — `[link.wasm32]` / `[link.test.wasm32]` are placeholders matching `[link.wasm]` and do not invoke a native linker) are rejected with the line number.
    Link settings merge strictly in order `[link]` → `[link.<os>]` → `[link.<target>]` (and for `pionc test` on that package, append `[link.test]` → `[link.test.<os>]` → `[link.test.<target>]`).
  - **Dependency C flags (`[link.dep.<pkg>]`, `[link.dep.<pkg>.<os>]`, `[link.dep.<pkg>.<target>]`)**: a package passes extra `cc_flags` to the `c_sources` of a package it depends on, directly or transitively, without editing that package's `pion.toml` (for example a host that links its own SQLite turning off the bundled amalgamation with `-DPION_SQLITE_EXTERNAL`).
    `<pkg>` is the dependency's `[package] name` (a valid dependency name, so it never contains `.`, and a package named `linux` or `test` is unambiguous behind the `link.dep.` prefix);
    the selector after it is one of the OS names or the 12 exact targets above.
    The only keys are `cc_flags` (string array) and `cc_flag` (one string);
    any other key, a malformed section (`[link.dep]`, `[link.dep.<pkg>.<bogus>]`, a third segment) and the table in a virtual workspace root (no `[package]`) are errors with the line number, and a repeated section appends in file order.
    The flags are appended after the dependency's own `[link]` → `[link.<os>]` → `[link.<target>]` `cc_flags`, per consumer in `[link.dep.<pkg>]` → `.<os>` → `.<target>` order, consumers in topological order (so the root package, last, overrides intermediate ones);
    a relative `-I<path>` resolves against the consumer's directory, and an `-O*` / `/O*` suppresses the default release `-Os`.
    A consumer depends on the dependency through `[dependencies]` edges, directly or through other consumers of the same build or test closure;
    `[dev-dependencies]` edges count only for the package under test itself (a build follows none, and a dependency's own dev edges never reach its dependents' tests).
    Consumers are the packages of the build (`build`, `run`, `bench`, `--emit-staticlib`, cross builds);
    under `pionc test` each tested package resolves them from its own test closure alone and links its own variant of each dependency object, so testing a workspace at once never mixes them: a dependency's own tests, a consumer without the table and one with it each link the objects their closure asks for, a variant shared by consumers with the same flags is compiled once, and a dependency's unchanged objects are compiled only when some tested package links them.
    The flags enter `eff_cc_flags` and so the `cstub` CAS key: the dependency's objects with and without them are separate cache entries and never collide.
    `pack(eff_cc_flags)` in that key (and in the variant identity) is length-prefixed (`<count>:` then `<len>:<flag>` per flag, `cas_pack_str_list`), so a flag holding a newline never collides with two flags.
    A git package declaring the table is checked out in full, like one declaring `cc_flags`.
  - **C/C++/ObjC stub compilation (`c_sources`)**: each package's active `c_sources` are compiled in topological order (`.cc`/`.cpp`/`.mm` with `$CXX` or `c++`, `.c`/`.m` with `$CC` or `cc`),
    automatically passing `-I<runtime_dir>` (and `<runtime_dir>/../runtime` when `pion_rt.h` resides there) so stubs can `#include "pion_rt.h"`. Objects are written atomically to `$PION_CACHE_DIR/obj/cstub_<final_key>.o` (LRU-tracked,
    zero source-tree pollution, published under `index.tsv.lock` after pinning so concurrent evictors cannot race cold publishes) using two-layer `cstub-v5` ccache Direct Mode: `base_key = sha256("cstub-v5|" + target + "|" + pkg_name + "|" + compiler + "|" + cc_ver_fp + "|" + sys_env_fp + "|" + pack(eff_cc_flags) + "|" + rt_inc_dirs + "|" + norm_src + "|" + sha256_bytes(src))`,
    where `norm_src` is the source relative to the package root for mapped in-package sources, otherwise its canonical absolute path.
    GCC and Clang get `-fno-ident` and `-ffile-prefix-map=<package root>=.` (GCC before 8 or Clang before 10 gets `-fdebug-prefix-map` with an absolute key).
    Debug flags starting with `-g` other than `-g0` retain the absolute key because debug information can include the compilation directory.
    The generated file map's physical prefix is omitted from the relative key.
    The value `sys_env_fp` fingerprints `sysroot`, `PION_CSTUB_HASH_SYS_HDRS`, `CPATH`/`C_INCLUDE_PATH`/`CPLUS_INCLUDE_PATH`/`OBJC_INCLUDE_PATH`/`OBJCPLUS_INCLUDE_PATH`,
    `SDKROOT`/`DEVELOPER_DIR`/`TOOLCHAINS` (plus canonical SDK paths and `SDKSettings.json` content hashes on macOS/iOS whether `SDKROOT` is set or unset),
    and Windows `INCLUDE`/`EXTERNAL_INCLUDE`/`WindowsSDKVersion`/`WindowsSdkDir`/`VCToolsInstallDir`/`UCRTVersion`/`CL`/`_CL_`,
    paired with a `v4` dependency manifest `$PION_CACHE_DIR/obj/cstub_dep_<sha256(base_key + "|" + absolute source path)>.deps` (header count + lexical paths + `sysdirs:<k>` canonical directories of skipped versioned SDK/toolchain headers + `absent:<n>` negative-cache shadow paths + trailing `sha256:` integrity digest) recorded from the compiler's real dependency output (`-MD -MF` for GCC/Clang/MinGW/Zig with strict target/source verification,
    `/clang:-MD /clang:-MF` for `clang-cl`, `/sourceDependencies` for `cl.exe` parsed by a full strict JSON parser;
    older VS 2019 `< 16.7` `cl.exe` without `/sourceDependencies` degrades fail-closed to uncached recompilation). By default,
    headers whose lexical AND canonical paths both reside inside whitelisted versioned OS/SDK/compiler-toolchain trees (`/usr/lib{,64}/{gcc,clang}`, `/usr/lib{,64}/llvm-*/lib/clang`, `/System/Library`,
    `/Library/Developer/CommandLineTools`, `/Applications/Xcode*.app/Contents/Developer`, `<SystemDrive>/Program Files*/{Microsoft Visual Studio,Windows Kits,Microsoft SDKs,LLVM}`) are omitted from per-file content hashing (their canonical parent directories are recorded in `sysdirs:` and verified via `fs_is_dir` on cache HIT,
    while `/usr/include`, unversioned `/usr/lib*`, MSYS2, `/usr/local`, `/opt`, user `-isystem` directories, and project symlinks into OS headers remain content-hashed;
    set `PION_CSTUB_HASH_SYS_HDRS=1` to content-hash all system headers explicitly). Negative-cache `absent:` shadow candidates are always computed from the full compiler dependency list (including skipped SDK/toolchain headers) across higher-priority `[src_dir] + user_I_dirs + rt_inc_dirs` and project header parent directories — preserving zero false positives on pre-existing dual headers / `#include_next` and zero false negatives on newly introduced shadows.
    Manifests store lexical absolute header paths preserving symlinks and `..` segments (so retargeting a symlinked header or symlinked directory always misses) and hash raw bytes via `pion_cli_sha256_file` (bypassing in-process hash memos on cold publish, followed by post-hash race verification). On cache HIT, `pionc` verifies every recorded header's content hash, every `sysdirs:` directory's existence, and every `absent:` negative-cache path;
    on compile-time race detection (`pion_cli_path_change_ms` / `pion_cli_lpath_change_ms` walking source, headers, ancestor directories, and intermediate symlink components + targets against `pre_hash_ms`, or post-compile source hash mismatch), `.deps` publication is skipped fail-closed so the next run self-heals.
  - **Linker & binary cache key**: when all packages have no `frameworks`, `search_paths`, `rpaths`, `objects`, `flags`, or C++ sources/libs (`has_cxx`), macOS keeps its direct `ld` fast path.
    Otherwise both macOS and Linux link through `$CXX`/`c++` (when `has_cxx`) or `$CC`/`cc` with argument order `obj_paths` (including `cstub_*.o`) → `libpionrt.a` → `objects` → `-L<search_paths>` → `-Wl,-rpath,<rpaths>` → (macOS: `-framework <fw>`) → `-l<libs>` → `flags` → (Linux: `-Wl,--as-needed -lm -Wl,--no-as-needed -lpthread`, with a plain `-lm` when `flags` leave `--as-needed` on, Android the same without `-lpthread`, Windows MinGW `-lm -lws2_32`).
    When `objects`, `libs` or `flags` are non-empty and the runtime is an archive (by its `!<arch>` / `!<thin>` magic, whatever its file name), `libpionrt.a` is named once more right before libm, so a single-pass archive linker (GNU `ld.bfd`) also resolves runtime members only those inputs reference, such as `pion_math.o`.
    On ELF, when `flags` leave `--whole-archive` on, that second name is wrapped as `-Wl,--no-whole-archive <libpionrt.a> -Wl,--whole-archive` (the state set and restored by hand: Zig's linker driver rejects `--push-state`).
    The CAS link key records that rescan under a stable placeholder for the runtime path (the runtime's content, archive or object, is keyed on its own).
    Linux ELF links default to a content-derived `-Wl,--build-id=sha1` for fast image identity and symbol lookup.
    Windows MinGW links disable PE timestamps with `-Wl,--no-insert-timestamp` (Zig already omits them), and MSVC ABI links use `/Brepro` and `/PDBALTPATH:%_PDB%` to omit the directory from embedded PDB paths.
    For macOS executables, `pionc build` passes `-final_output` to ld64 to set the ad-hoc identifier independently of the output basename and keeps the content-derived `LC_UUID` required by recent dyld.
    The default identifier is `pion.bin.<root_pkg>` using the CAS-safe package stem (up to 64 characters, unsafe characters replaced by underscores).
    `--sign-id <id>` overrides it with a nonempty ASCII identifier containing only letters, digits, dots, underscores and hyphens, with no leading hyphen.
    The effective identifier enters the binary cache key even when all object contents are unchanged, and cache copies retain the same signature.
    Linux ELF executables and shared libraries (not Android, whose loader before API 23 reads only SysV `.hash`) also get `-Wl,--hash-style=gnu`, so only `.gnu.hash` is emitted (about 1 KB less than with a SysV `.hash` beside it), unless a `flags` entry sets the hash style itself — `--hash-style[=…]` as its own argument (also after `-Xlinker`) or as a comma-separated item of `-Wl,…` (`-Wl,--hash-style=both`, `-Wl,--hash-style,sysv`) — which is then left to the user (a path such as `-Wl,-rpath,/opt/hash-style/lib` is not).
    Both `pionc build`/`run` and `pionc test` include all resolved link options plus pure-content fingerprints (explicit CAS keys for CAS-produced `.o`s, streaming `pion_cli_sha256_file` for external `objects` and `.rc` resource directories — zero `mtime` in any CAS key so cross-runner cache restores achieve 100% HIT).
  - **Compile-time builtins** (§3.3) and the CAS: every cache key (`cas_compute_key`, `cas_compute_unit_key`, the test source key) stays a function of the sources, signatures and options (`K0`), and so is a package's (unit's) list of builtin calls.
    A package without such calls is looked up and stored under `K0` exactly as before: no extra hashing or I/O on a hit, and on a miss one failed probe of `obj/<K0>.emb` (113 failed system calls in a cold build of the compiler's 53 units, about 1 ms).
    A package with calls stores nothing under `K0` but `obj/<K0>.emb` (`pion-embed-req-v1\t<K0>\t<lines>\t<sha256 of the body>` and one line per call: kind, hex literal, hex source path below the package root, call line and column, name line and column;
    written atomically and recorded in the CAS index under `K0`;
    the one function that writes `.pionsig` / `.pionstub`, `drv_publish_sig_stub`, refuses a package with calls under its `K0`, and `scripts/check-invariants.sh` checks that nothing else writes them), and every artifact (`.pionsig`, `.pionstub`, `.ssa`, `.o`, unit manifest, test metadata, check signatures;
    a unit's `usig/` signature stays keyed by its source, which alone determines it) under `K1 = sha256("pion-embed-k1\n" + K0 + "\n" + digest)`, where the digest covers each requested file's path below the resolved package root and content SHA-256, the package version and the value (or absence) of each requested define, and the self-contained blob mode.
    Only a `K0` miss reads `obj/<K0>.emb` (a missing, truncated, altered or other-version record is a plain miss), resolves it again (so a file deleted since the last build fails `check` and `build` alike) and looks up `K1`;
    a compilation records the list it found and moves a package compiled for the first time since its sources changed from `K0` to `K1`. A list that differs from the one recorded for the same `K0` is `E_EMBED_INTERNAL`. Editing an embedded file rebuilds the packages (units) that embed it;
    their signature bytes are unchanged, so dependents hit.
    A multi-file unit's `K1` covers only that unit's calls.
- **Standard library dependencies (`{ std = true }`)**: `<name> = { std = true }` (optionally `package = "<std name>"` to alias it) depends on package `<name>` of the standard library that ships with the running `pionc`, the way Go's `GOROOT/src`, Rust's sysroot or Zig's `lib/std` do: its version is the toolchain's. There is no implicit import (`std/json` coexists with a registry `json` under another alias). `std = true` excludes `path`, `git`, `tag`, `rev`, `branch`, `subdir`, `registry`, `version` and `workspace = true` (manifest error with the line number);
  `std = false` is the same as leaving the key out, and `[workspace.dependencies]` may declare it for members to inherit with `{ workspace = true }`.
  - **Resolution** (same order as the runtime sources): `$PION_SRC/std` (a source checkout), `<pionc dir>/../share/pion/std` (an installed prefix or release archive), `<pionc dir>/../std` (`out/pionc*` of a checkout);
    the root is probed once per load, only when the graph has a `{ std = true }` edge.
    `scripts/install.sh` and `scripts/package-release.sh` ship `share/pion/std/<pkg>/` (each package's `pion.toml`, sources and `csrc/`, without `e2e/` or `*_test.pion`) through `scripts/stage-std.sh`.
  - **Identity & caches**: `source_id = std|<name>` and `canon_id = <name>__sha256("std|<name>")[0..8]`. Object, `.pionsig`, `usig`, `fsum` and `testbin` caches key on the files' contents, so editing or upgrading the standard library rebuilds exactly the packages it changes and an unchanged one hits from any std location.
    Pion objects of std packages therefore hit across std locations (worktrees, installs), while their `c_sources` (`csrc/`) objects follow the `cstub-v5` rule with a separate dependency manifest per source location.
  - **`pion.lock`**: std dependencies are never written to it (no network, no rev, no content hash), so `--locked` / `--offline` builds keep working with the same lock after a toolchain upgrade;
    a std-only graph writes no `pion.lock`.
  - **Not local**: like git packages, std packages are never selected by `pionc test` / `lint` and their `[dev-dependencies]` are never resolved;
    `pionc fetch --json` reports them with `"source":"std"`.
  - **Errors** (exit `1`, `--json`: `{"ok":false,"code":"...","error":"..."}`, text: `error[CODE]: ...`): `E_STD_NOT_FOUND` — no standard library in any of the three places (reinstall with `scripts/install.sh` or set `PION_SRC=<pion checkout>`);
    `E_STD_UNKNOWN_PACKAGE` — no `<std root>/<name>/pion.toml` (the error lists the available packages and suggests `pionc add <name>` for a registry package).
  - **Unit of the package-graph warnings**: one checked root, i.e. the dependency closure (the root and its transitive dependencies along the edges the command resolves) of a package the command checks: for `pionc check`, every package `--package` / `--exclude` select (all of them without filters) over production `[dependencies]`;
    for `pionc lint`, every package of the graph, its own `[dev-dependencies]` joining its `[dependencies]` at the first hop only (a dependency's dev-dependencies never reach the root's build) and production `[dependencies]` beyond;
    for `pionc check --server`, the root package (`--package`) over production `[dependencies]`.
    A warning needs two copies inside one such closure, so workspace members that each use their own copy and never meet in one closure are not warned;
    a graph without any `declared_name` under two `canon_id`s skips the closures altogether.
  - **`W_STD_DUPLICATE`**: a closure holding `std|<name>` and another package `<name>` loaded from a directory `.../std/<name>` (a `git` dependency with `subdir = "std/<name>"`, or a `path` into a pion checkout) has two distinct, type-incompatible copies;
    they are never unified.
    `pionc check`, `pionc check --server` and `pionc lint` keep their exit code and append `"warnings":[{"code":"W_STD_DUPLICATE","package","dir","message","fixit"}]` to their JSON (the field is present only when non-empty), the fix-it naming `<name> = { std = true }`.
  - **`W_DUPLICATE_PACKAGE`**: a closure that holds one `declared_name` under two or more distinct `canon_id`s (from two or more sources: a `git` dependency and a local `path` copy, two repositories, two `subdir`s or two revisions that no root pin unifies) compiles and links every copy separately (each copy's code and data land in the binary) and their types do not mix.
    Multi-source coexistence stays legal (§1), so this is a warning only, in the same `warnings` field and with the same rules as `W_STD_DUPLICATE` (never changing `ok`, the exit code or any CAS key), after the `W_STD_DUPLICATE` objects.
    The copies `W_STD_DUPLICATE` reports in that closure are left out, so a `std` package and its `.../std/<name>` copy are reported once;
    a further copy elsewhere is still a `W_DUPLICATE_PACKAGE` (listing `std <name>` among its sources).
    One object `{"code":"W_DUPLICATE_PACKAGE","package":"<name>","sources":[...],"paths":[...],"message","fixit"}` per affected name, in byte order of the name;
    `sources` are the union over the warned closures of the copies' sources, deduplicated and sorted (the message's count is their number), in the form of the `E_TYPE_MISMATCH` fix-it (`git <url>@<rev[0..12]>`, `git <url>@<rev[0..12]> (subdir <s>)`, `path <rel_locator>` with every `|` of the locator kept, `std <name>`);
    a `path` locator is relative to the anchor (the workspace root or the standalone root package directory), so a target outside the anchor spells the segments climbing out of it (`../../opt/x/json`, or `../D:/x/json` across Windows drives);
    each listed source meets at least one other in some checked closure, not necessarily all of them in one;
    `paths[i]` gives a shortest chain of declared package names from a checked root to `sources[i]` in a warned closure (e.g. `app -> glass -> view`), breaking equal-hop ties by byte order of the chain.
    The message shows the first four chains with their sources and counts any remaining sources.
    The fix-it is to make every package depending on `<name>` take it from the same source (the same `git` url, rev and subdir, or the same `path`), `sources` listing the ones in use.
- **Git dependencies, `pion.lock`, `--locked` & `--offline`**: git dependencies resolve into the global shared cache `$PION_CACHE_DIR/git/` (default `~/.cache/pion/git/`): bare repos `repos-v2/<sha256(url)>.git` configured with `gc.auto=0` / `maintenance.auto=false` and populated via batched shallow `--no-tags --depth=1` fetches (up to 64 locked commits per canonical URL in one call, or targeted `--depth=1` ref fetch for unlocked `tag`/`branch`/`HEAD`/full-hex `rev`, anchoring OID-fetched commits under `refs/pion/keep/<rev>` so `git gc` never collects commits needed for offline re-materialization after pruning, and falling back automatically to `--unshallow` full fetch on remotes that reject shallow OID wants;
  isolated from legacy `repos/<sha256(url)>.git` full mirrors so older `pionc` binaries sharing the cache never hit shallow repos,
  while pre-existing legacy mirrors are reused read-only when they already hold a locked `rev`), full read-only checkouts `checkouts/<rev>` (no `.git`,
  paired with `checkouts/<rev>.ro` containing `"1\n"` for full backward compatibility with older `pionc` binaries sharing the cache), and sparse pure-Pion monorepo checkouts `sparse/<rev>` (no `.git`,
  materialized via an isolated `GIT_INDEX_FILE` checkout and paired with `sparse/<rev>.ro` containing sorted `"sub:<subdir>\n"` lines). Both full and sparse checkouts are created atomically (writing `.ro` before initial directory rename) or merged incrementally without disturbing already-sealed files under `<co>.flock` and shared zero-copy by every worktree;
  pre-upgrade writable `checkouts/<rev>` without `.ro` are repaired once in-place even under `--offline` (unsealed `sparse/<rev>` never promotes to full).
  A checkout is reused only if it contains the requested package's `pion.toml` inside the checkout, preferring the full tree over a sparse tree sealed for that subdirectory.
  If a partial cache restore omitted the manifest, the resolver tries both local mirrors and fetches the locked commit if necessary, merging missing read-only entries without replacing existing files.
  Incremental merges publish missing manifests only after installing the other entries throughout the tree.
  Missing in-repository `path` dependencies and enclosing workspaces are recovered at the same revision without a new lock entry.
  Workspace inheritance checks ancestor manifests up to the repository root, even when the member and workspace are in separate checkouts of that revision.
  The repository root need not contain a manifest.
  Sparse seals include transitive path packages so pruning keeps the sparse tree until the full tree covers them.
  If neither mirror has the commit, `--offline` (including `install --offline`) reports the effective git cache root and its source.
  For an incomplete full checkout or a sparse checkout sealed for the requested package, the error also identifies the checkout and missing manifest.
  A commit verified to lack the requested package still reports `no pion.toml at` the requested location.
  Sparse `subdir` checkouts compute the complete intra-repo transitive closure from `pion.toml` (one `git ls-tree -r -t -z` plus one `git cat-file --batch` per dependency level,
  never a `git` run per file: enclosing `[workspace]` manifests, ancestor `.gitattributes` checked out first for byte-identical line endings,
  and relative `path` dependencies) and conservatively fall back to a full commit checkout in `checkouts/<rev>` whenever any package in the closure declares native `c_sources`/`rc_sources`/`objects`/`search_paths`/`rpaths`/`cc_flags`/`flags`,
  a symlink, a root-referencing path, or an unparseable manifest.
  `<root>/pion.lock` pins each git dependency to a full commit (40 or 64 lowercase hex digits;
  anything else is a parse error) (`version = 1`, then `[[package]]` tables with `name`, optional `package`, `git`, `ref`, `rev`, `subdir`, sorted);
  legacy v1 lockfiles without `package` remain 100% readable (treating `name` as the package name), distinct `ref`s of the same package/repo coexist cleanly, and ambiguous matching entries with different `rev`s fail with an error.
  A locked dependency whose sealed checkout contains the requested manifests runs no `git` at all;
  tags and full revs resolve from the local repo, branches and HEAD always fetch.
  Only `<root>/pion.lock` is ever written, and only when it changes.
  Passing `--locked` or `--offline` to `check`/`build`/`run`/`test`/`fetch` forbids silently rewriting `pion.lock` (`--locked` requires all git deps to match `pion.lock`;
  `--offline` forbids network git fetch).
- **`pionc fetch [--locked] [--offline] [--json] [dir]`**: resolves every git dependency (including every local package's `[dev-dependencies]`), writes/verifies `pion.lock`, and prints `{"ok":true,"lock":"...","git_cache":"...","packages":[{"name","canon_id","dir","source":"path|git|std"}],"git":[{"name","git","ref","rev","subdir"}]}`.
  A failure (no `pion.toml`, a failed load) exits `1` with `{"ok":false[,"code":"..."],"error":"..."}` on stdout under `--json`, the `error:` line on stderr otherwise.
- **Git-index registry**: a registry is any git repository (URL or local path) holding a root `catalog.json` and/or one `index/<name>.toml` per package: `name = "..."` (optional, must match), `version = "..."`, `git = "..."`, at most one of `tag` / `rev` / `branch`, optional `subdir`. Its index is mirrored in `$PION_CACHE_DIR/registry/<sha256(url)>.git` (default `~/.cache/pion/registry`;
  `url` is the normalized source below), refreshed on every `add`/`update` that reads it (no TTL);
  the package itself resolves like any git dependency.
  Every `git` call that takes an external URL passes it after `--`, and a registry or git URL (or revision) starting with `-` is refused, so no URL can become a `git` option;
  `git` always runs with `GIT_TERMINAL_PROMPT=0` and `GIT_ALLOW_PROTOCOL=file:http:https:ssh` (no `ext::` or other transport helpers) and `--literal-pathspecs` with `GIT_LITERAL_PATHSPECS=1` (every path it is given is matched literally, glob characters included;
  an inherited `GIT_GLOB_PATHSPECS`, `GIT_NOGLOB_PATHSPECS` or `GIT_ICASE_PATHSPECS`, which git refuses alongside literal pathspecs, is removed for the child), and its stderr never reaches the terminal raw: on POSIX hosts it is captured (by the `sh` that runs `git`, in a `$(...)` command substitution: no `mktemp`, `env`, `cat` or `rm` child and no temporary file) and, when the command fails, appended to the error with every control character neutralized;
  on Windows hosts (no `sh`) it is discarded.
  Mirrors are cloned into a temporary directory created exclusively by the runtime's `pion_fs_mkdir_excl_status` (POSIX `mkdir(path, 0700)` / Windows `CreateDirectoryW`;
  no subprocess, no command interpreter;
  each try takes a fresh `pion_cli_next_seq`, only a taken name moves on, up to 32) and renamed into place;
  failing to create one is an error.
  A mirror's only published reference is its detached `HEAD` (also its `git gc` reachability root): a mirror is cloned aside, must resolve `HEAD` to a commit (an empty registry, or one whose `HEAD` names no commit, is never cached), gets `update-ref --no-deref HEAD <commit>`, and only then is renamed into place — an unusable mirror left by an older pionc is replaced the same way, never fetched in place, under an exclusive kernel lock on the file `<mirror>.replace.flock` (`pion_fs_trylock`: `flock` / `LockFileEx`, released by the kernel when the holder exits or is killed;
  the lock file stays;
  upgrading assumes no concurrent older `pionc` process still holds an active legacy `<mirror>.replace.lock` directory lock, while leftover `.replace.lock` directories are ignored) and re-checked under that lock, so a mirror repaired concurrently is kept as the winner;
  if swapping in the new mirror fails and the old one cannot be moved back, its backup is kept and its path reported;
  and a symbolic `HEAD` left by an older pionc is migrated once with a compare-and-swap `update-ref --no-deref HEAD <old> <old>` (a concurrent publish is never overwritten). A refresh writes no ref before its network steps: a single `fetch --prune -- origin +refs/heads/*:refs/heads/* +refs/tags/*:refs/tags/*` (which never moves a detached `HEAD`), `ls-remote --symref origin HEAD`, and an explicit fetch of the advertised branch or detached commit when it is not yet local;
  only then is the advertised commit published with one atomic compare-and-swap `update-ref --no-deref HEAD <new> <old>` against the commit the refresh started from (no network), so a slower refresh never overwrites a newer concurrent publish (it fails as `stale` and reads the winner), and the stamp is renewed.
  Any failure (unreachable remote, an upstream `HEAD` that advertises no commit, a deleted or force-pushed branch) leaves `HEAD` on the last published commit, so that snapshot stays readable (`search` reports `stale`, `--offline` keeps working) and the stamp is not renewed;
  every ref update is checked.
- **Registry source (shared by `add` and `search`)**, first match wins: (1) `--registry <url_or_path>` (a local path is relative to the working directory);
  (2) `[registry] url` of the project's `pion.toml` (a local path is relative to **that `pion.toml`'s directory**;
  for `search`, the `pion.toml` in the working directory — none is fine, an unreadable or unparsable one is `E_INVALID_MANIFEST` even when `--registry` is given);
  (3) `$PION_REGISTRY` (`""` counts as unset;
  `none` / `off`, any case, disable level 4 and fail with `E_REGISTRY_DISABLED`, never overriding levels 1–2;
  a local path is relative to the working directory);
  (4) the official registry `https://github.com/AFK-surf/pion-packages.git` (a private repository: reading it needs git access to it). A location containing `://`, or scp-style `[user@]host:path` (a `:` before any `/` or `\`, not a Windows drive letter such as `C:`), is a remote URL kept as given;
  anything else is a local path (`/...` and Windows drive paths `C:`, `C:/...`, `C:\...` are absolute;
  a bare `C:` is the drive root `C:/`, while `g:repo.git` is an scp-style remote). An empty `--registry ""` is `E_INVALID_ARGS`. Local paths are made absolute and normalized (`.`/`..` folded, byte for byte so UTF-8 directory names survive) before keying the mirror, so the same registry reached through a `pion.toml`-relative and a working-directory-relative path shares one mirror.
  `pionc update` keeps using the `registry` each dependency recorded in `pion.toml`.
- **`pionc add [--json] [--dev] <name> (--std | --path <p> | --git <url> [--tag <t>|--rev <r>|--branch <b>] [--subdir <s>] | [--registry <url_or_path>]) [dir]`**: sets `[dependencies] <name>` (with `--dev`: `[dev-dependencies] <name>`) in `pion.toml` in place (only that line changes;
  idempotent), resolves it into the shared cache and `pion.lock`, and prints `{"ok":true,"action":"add","package":"...","source":"path|git|registry|std","location":"...","version":"...","rev":"...","dev":bool,"changed":bool}`. Adding a name that already sits in the other table is an error (run `pionc remove` first). `--std` writes `<name> = { std = true }` (no network;
  `"location"` is the standard library package directory, `"version"` and `"rev"` are empty) and is exclusive with `--path` / `--git` / `--registry` (`E_INVALID_ARGS`);
  an unknown name or a missing standard library fails with `E_STD_UNKNOWN_PACKAGE` / `E_STD_NOT_FOUND` and restores `pion.toml`. Without `--path`/`--git` the registry is chosen as above (with `$PION_REGISTRY=off` and no other source: `{"ok":false,"code":"E_REGISTRY_DISABLED","error":"no source for ..."}`). A git source whose `pion.toml` declares another package name, an unknown registry package or a failed fetch print `{"ok":false,"error":"..."}` and restore `pion.toml` and `pion.lock` byte for byte.
- **`pionc search [--json] [--offline] [--refresh] [--registry <url_or_path>] [--category <cat>] [query...]`**: lists the registry's packages.
  - *Matching*: every query word (arguments split at ASCII whitespace;
    `--` ends options) must occur, ASCII case-insensitively, in the package's `name`, `summary` or one of its `keywords` (AND);
    `--category` keeps only packages whose `category` equals it ASCII case-insensitively (an empty category never matches). No query lists every package.
    Order: a word equal to the name, then a word prefixing the name, then the rest;
    ties by name (byte order).
  - *Freshness*: the mirror records the wall-clock time of its last **successful** clone/fetch that left `HEAD` resolving to a commit (`.pion_last_fetch`;
    a failed fetch never renews it). Online, a mirror fetched less than 10 minutes ago is read without `git fetch`;
    `--refresh` always fetches.
    If the clone/fetch fails (offline, a concurrent ref lock) and the mirror's `HEAD` still resolves to a commit, the cached index is used and the result carries `"stale":true` (human mode: a warning on stderr). A mirror whose `HEAD` resolves to no commit (none cached, an empty repository, a default branch that is gone) is unusable: `E_REGISTRY_UNREACHABLE`. `--offline` never runs a clone/fetch nor creates any directory: it reads a usable mirror or fails with `E_REGISTRY_UNREACHABLE`. `--offline` with `--refresh` is `E_INVALID_ARGS`.
  - *Snapshot*: `HEAD` is resolved once to a commit OID and every read uses that commit.
    If the commit's root has `catalog.json`, it is the only source: strict RFC 8259 JSON (UTF-8 checked) with `"schema_version": 1` and a `packages` array of objects with `name` (required, a valid package name `[A-Za-z_][A-Za-z0-9_-]*`) and optional `version`, `tag`, `subdir`, `category`, `summary` (strings), `keywords`, `deps` (string arrays), `wasm32`, `world_free` (booleans);
    a missing optional field takes its default, an explicit `null` is a type error;
    unknown keys are ignored.
    Invalid JSON, a wrong field type, an invalid name or another `schema_version` is `E_REGISTRY_INVALID_CATALOG` — never a silent fallback.
    Only when `catalog.json` is absent are the legacy `index/` entries read: the regular-file children of `index/` (listed with `catalog.json` by one non-recursive `git ls-tree -t -z -- catalog.json index/`, so nested trees under `index/` are never read) named `<name>.toml` with a valid package name (`.gitkeep`, subdirectories and other names are skipped), fetched with one `git cat-file --batch` (stdin is the OID list in a private temporary file, a fresh `0700` directory under `$TMPDIR` removed right after, so the command line stays constant-size whatever the count, environment or stack limit;
    output split by each header's exact byte size, trailing bytes rejected;
    on Windows, or without a temporary file, one `git cat-file blob` per entry) and parsed as index entries (`category`, `summary`, `keywords`, `deps` empty, `wasm32` / `world_free` `null`). A commit with neither, or an unparsable entry, is `E_REGISTRY_INVALID_CATALOG`.
  - *Output*: `--json` prints `{"ok":true,"registry":"...","source":"flag|manifest|env|default","commit":"<oid>","format":"catalog|index","stale":bool,["warning":"...",]"count":N,"packages":[{"name","version","tag","subdir","category","summary","keywords":[...],"deps":[...],"wasm32":bool|null,"world_free":bool|null,"installable":bool}]}` (`installable`: the same commit has `index/<name>.toml`, i.e. `pionc add <name>` can resolve it;
    `wasm32` / `world_free` are `null` whenever the registry does not state them — a `catalog.json` entry that omits the key, or any legacy `index/` entry — while an explicit `null` inside `catalog.json` is rejected as above);
    strings are copied byte for byte (UTF-8 kept as is, only `"`, `\`, control characters and DEL escaped;
    a malformed UTF-8 byte becomes `\ufffd`). Zero matches is success (`"count":0,"packages":[]`, exit `0`). Human mode prints one `name  version  category  summary` row per package with every C0/C1 control character and DEL replaced (no escape sequence from a registry reaches the terminal), then the count and an `install: pionc add <name> [--registry <url>]` hint for the first installable, validly named match (the registry shell-quoted when needed;
    none when nothing is installable, or when a `--registry` location contains control characters and so cannot be shown losslessly).
  - *Errors*: exit `1` with `{"ok":false,"code":"...","error":"..."}` (`--json`) or `error[CODE]: ...` on stderr.
    Stable codes: `E_INVALID_ARGS` (unknown option, missing option value, `--offline --refresh`, a registry starting with `-`), `E_INVALID_MANIFEST`, `E_REGISTRY_DISABLED`, `E_REGISTRY_UNREACHABLE`, `E_REGISTRY_INVALID_CATALOG`.
- **`pionc check --fix [--include-tests] [--jobs <n>] [--package <name>|-p <name>]... [--exclude <name>]... [--json] [path...]`**: runs up to 3 fix rounds, applying the `"machine"` edits as non-overlapping `TextEdit` patches per file in descending byte-offset order atomically (a `"maybe"` edit is never applied: it stays on its diagnostic in the output for the caller to judge), then re-checks and prints `{"ok":bool,"fixed":N,"files":[...],"diagnostics":[...]}` (exit `0` when clean, `1` when diagnostics remain).
- **`pionc remove [--json] <name> [dir]`**: removes `<name>` from `[dependencies]` or `[dev-dependencies]` in `pion.toml` (preserving all other comments, formatting, and sections), prunes unreferenced entries from `pion.lock` when present, and prints `{"ok":true,"removed":"<name>","manifest":"..."}`.
- **`pionc doctor [--json]`**: verifies toolchain self-location and host dependencies (`version`, `host_target`, `pionc`, `qbe`, `rt_lib`, `wasm_rt`, `std` (`{"path","exists","packages":[...]}`: the standard library root `{ std = true }` resolves in and its package names;
  informational), `cc`, `cxx`, `win_abi`, `wasm_opt`, `wasm_opt_version` (its trimmed `--version` output, the one its CAS tag keys on;
  `""` without a `wasm-opt` or when it cannot be run), `node`, `git`, `cache_dir`, `cache_files`, `cache_bytes`, `cache_max_mb`, `cache_fp`);
  `cache_fp` lists the inputs of the host target's two compiler fingerprints (§6 "Compiler Fingerprint"), so comparing two machines' outputs shows why their CAS keys differ: `{"mode":"error","error"}` when a toolchain file cannot be read (`E_CACHE_FP`), else `{"mode":"semantic"|"image"[,"image_reason"],"front","host","abi","pionc_semid","pionc_image","qbe_src_id","qbe_sha256","qbe_bytes","rt_sha256","rt_bytes","simd_sha256","direct_obj","target_tags","salt"}` (`mode` `image` means `front == host`, and `image_reason` says which semantic identity is missing);
  exits `0` iff core dependencies (`qbe`, `rt_lib`, `cc`) exist.
- **`pionc doctor --target <spec>[,<spec>...] [<project>] [--json]`**: per target (§6.1), whether its C toolchain is ready and what `pionc` will use, without building: `{"ok":bool,"targets":[{"target","base","libc","cross","ready","driver_source","driver","driver_version","cc_command","link_flags","rt_cflags"[,"packages"][,"code","error"]}]}`. `target` is the canonical spec name, `driver_source` is `env:CC`, `auto:zig(PION_ZIG)`, `auto:zig(PATH)`, `auto:cross-gcc`, `default` (the pre-existing defaults) or `none`, `cc_command` is the driver argv prefix every compile and link starts with (§6.1), `link_flags` what links add after it for the driver / libc (`-Os`, `-g`, `-static`;
  text output prints them as `link adds:`), and `rt_cflags` the probed runtime flags a cross runtime build would use.
  With a `<project>` (a package directory, its `pion.toml` or a workspace root, loaded read-only and offline;
  one that does not load is `E_DOCTOR_PROJECT`), `packages` lists, per package of its production graph with native inputs for the target, `{"name","libs","lib_tables","c_sources"}`: the system libraries it links with the `[link]` / `[link.<os>]` / `[link.<target>]` table each comes from (`[link.linux] libs = ["ssl", "crypto"]`), and its resolved `c_sources` — what the target's sysroot must provide for a cross build (Zig bundles only libc). A project path without `--target` is an error.
  A target that is not ready carries the same `code` / `error` a build would fail with (`E_CROSS_NO_TOOLCHAIN`, `E_TARGET_LIBC_NEEDS_ZIG`);
  the exit status is `0` iff every target is ready.
  Without `--target` the host report above is unchanged.
- **Atomic output publishing**: every executable `pionc build`/`run`/`test` links (native CAS `bin/` entries, test binaries and `-o`) and every single-package Wasm32 / `--emit-obj` / CAS-copied `-o` file is first written under its own basename into a private staging directory `<dir>/.pion_ld.<pid>.<seq>` (created exclusively with `pion_fs_mkdir_excl_status`, `pid` from `pion_cli_getpid`, a fresh `seq` from `pion_cli_next_seq` on every attempt, so no two threads of one `pionc` (`test --jobs N`) ever try the same name and a removed name is never reused;
  a taken name (a same-pid leftover of an older process, a foreign file) is skipped and left untouched, up to 4096 names, and any other `mkdir` failure is an immediate error naming the path) next to the output — so the linker's `-o` carries the final basename and the staged name is never longer than the final one — then renamed into place only after the linker / writer succeeded and its staged output is a non-empty regular file (a tool exiting 0 with no, an empty or a symlinked output fails the build and replaces nothing;
  `wasm-opt` reads its input from a second private staging directory, so input and output never alias);
  the staging directories are removed recursively without following symlinks on success and failure alike (an entry's kind is checked with `lstat` first;
  symlinks and Windows junctions are removed themselves, never listed);
  a failure before publishing publishes nothing (a cleanup failure is appended to the tool error), and a cleanup failure after publishing fails the command with an error naming both the published output and the leftover staging directory (`published <out>, but failed to remove staging directory <dir>`). Directory/basename splitting uses the host's separators (`pion_cli_is_windows`;
  a backslash is an ordinary file-name character outside Windows). An extension-less Windows `<out>` is published as `<out>.exe` (matching the GCC/Clang drivers), and a Windows test binary's CAS index key carries the same `.exe` (`cas_linked_exe_name`). A CAS entry (binary hit, test binary, Wasm module, or a lost rename race's winner) counts as present only as a non-empty regular file (never a directory, symlink or 0-byte file);
  a lost rename race on a content-addressed CAS output (e.g. Windows refusing to replace a running binary) succeeds only then.
  For a user-named path (`-o`, `--emit-*`, `pionc fmt`/`check --fix` sources, `pion.toml`, `pion.lock`) a failed rename is always an error and an older file at that path is never reported as the output.
  Every read-modify-write of `$PION_CACHE_DIR/index.tsv` (CAS record/evict, `pionc cache prune`) and `pionc cache clear` / `pionc clean` hold a blocking exclusive `pion_fs_lock` on `index.tsv.lock` (never removed) and publish the new index strictly.
  When the lock cannot be taken, or anything other than a readable regular file sits at `index.tsv` (checked with `lstat`: a directory or a symlink, dangling or not), the index and every cached file are left untouched: builds skip the LRU update, while `cache prune` / `cache clear` / `clean` fail (non-zero exit, `ok:false`);
  `cache prune` also fails when the index cannot be written, and `cache clear` / `clean` when it cannot be removed.
  `pionc build --no-wasm-opt` is equivalent to `PION_NO_WASM_OPT=1` and bypasses optimizer discovery even with `--release` and an explicit `PION_WASM_OPT`.
  Single-package Wasm32 CAS keys include whether (and which) `wasm-opt` ran.
  The `wasm-opt` identity in every Wasm32 key is the SHA-256 of the optimizer binary's content plus its `--version` output and the fixed pass options, never its path or timestamps, so the same optimizer restored into another directory or onto another machine hits the same entries;
  only a binary that cannot be read falls back to its canonical path, size and change time.
- **`pionc cache stats|prune|clear [--all] [--git-max-mb <N>] [--json]` & `pionc clean [--all] [--json]`**: inspects CAS buckets (`obj`, `bin`, `sig`, `git`, including `git_checkouts` and `git_sparse`), runs LRU eviction on CAS against `$PION_CACHE_MAX_MB` (respecting active peer pins in `pins/`) **and** on `$git_root/{checkouts,sparse}` against `--git-max-mb <N>` / `--git-max-mb=<N>` > `$PION_GIT_CACHE_MAX_KB` > `$PION_GIT_CACHE_MAX_MB` > CAS budget (`$PION_CACHE_MAX_KB` / `$PION_CACHE_MAX_MB`, default `2048 MB`, clamped safely against `Int64` overflow), or explicitly wipes build caches (`clear` / `clean` is an explicit full wipe and does not preserve active peer pins;
  `--all` also clears `git/` and `registry/`). Git checkout pruning preserves bare repos (`repos/`, `repos-v2/`), lock files (`*.flock`), active process-lifetime kernel-locked peer pins in `$git_root/pins/<pid>_<ts>_<seq>.pin` + `.pin.lock` (registered pin-before-check via non-blocking `trylock` under `pins.flock`;
  if any live peer `.pin.lock` has a missing, unreadable, or malformed `.pin` file, pruning fails closed and skips checkout eviction for that round), and a grace window (`$PION_GIT_PRUNE_GRACE_MS`, default `60000 ms`). Both LRU eviction and reclamation of superseded `sparse/<rev>` directories (when the sealed full checkout contains the manifests for every sealed sparse subdirectory) respect live peer pins and `$PION_GIT_PRUNE_GRACE_MS`, moving evicted directories atomically into `<git_root>/trash/` under `pins.flock` + non-blocking `trylock(<co>.flock)` and removing read-only trees outside all locks without following symlinks;
  reuse updates throttled `<co>.used` timestamps per `$PION_GIT_LRU_TOUCH_MS` (default `60000 ms`). `pionc cache prune --json` includes `git_evicted`, `git_failed_evictions`, `git_before_bytes`, `git_after_bytes`, and `git_max_bytes`, and folds swept git `trash/` / stale `*.tmp.*` / orphan `.ro` & `.used` leftovers into `orphans_removed` and `orphan_bytes_removed`. Note for mixed-version upgrades: pre-pin older `pionc` binaries do not write git peer pins or `.used` markers and are protected only by `$PION_GIT_PRUNE_GRACE_MS`;
  upgrade concurrent builders sharing a cache before enabling aggressive pruning.
- **`pionc cache pack-ci [--cache-dir <dir>] [--git-dir <dir>] [--locks <p1,p2,...>] [--drop-ssa] [--drop-testbin] [--drop-testmeta] [--drop-testres] [--drop-bin] [--used-since <unix-seconds>] [--max-mb <N>] [--json]`** (first-class CI cache governance;
  downstream repositories must not delete CAS/git-cache subdirectories with their own scripts): shrinks the caches to what a later CI job can reuse, right before they are saved.
  The CAS root defaults to `$PION_CACHE_DIR` / `~/.cache/pion/cas`;
  the git cache to `--git-dir` > `$PION_GIT_CACHE_DIR` > `$PION_DEP_CACHE_DIR/git` > `<--cache-dir>/git` (only when `--cache-dir` is given) > the default chain of `pionc cache stats`;
  both go through the same `..`/symlink validation as `cache stats`/`clear --all`. **Always removed** (per-process, never reusable): dead `pins/` sessions (live kernel-locked ones are kept, and the keys they pin are protected from every removal below), stale `ssa_tmp/` / `ws_stage/` / `priv_obj/` stages (`.gc.lock` + per-stage `.lock` protocol;
  a `.pion_ws.*` directory whose `.lock` can be taken goes at once, whatever its pid or age, and one whose `.lock` is held always stays;
  a `.pion_ws.*` without a `.lock` and a `.reaping.*` go once 60 s old;
  with no live peer CAS session — re-checked after `index.tsv.lock` is released — they go at once when the pid in their name is gone or there is none (what a run killed seconds before left), and so does any other name `pionc` does not create there;
  a live pid only keeps such an entry from going early, never past the 60 s;
  an entry is never followed: a symlink is unlinked and counts nothing;
  the root goes when empty), unheld `inflight/` single-flight locks (only when no live peer CAS session exists), `.pion_ld.*` / `.pion_ws.*` / `.reaping.*` / `*.tmp.*` leftovers in the CAS root and every bucket, `ssa/` included (only when no live peer CAS session exists — re-checked under `index.tsv.lock` for each directory — and kept at any age otherwise), the bare git mirrors `repos/<sha256>.git` and `repos-v2/<sha256>.git` (each under a non-blocking `trylock(<repo>.flock)`, moved into a locked `trash/` stage and deleted outside all locks;
  `.flock` files stay;
  a build then reuses `checkouts/<rev>` / `sparse/<rev>` without any fetch, `--offline` included), stale `trash/` stages, superseded `sparse/<rev>` and `*.tmp.*` checkout leftovers.
  **Always adopted** first (under `index.tsv.lock`): a row for every finished artifact no row owns but a key does, and the corrected size of every row whose files add up to another (`adopted_index_rows`: rows added;
  see the CAS sweeper), so a run killed before it wrote the index saves its progress.
  Unadoptable orphans (such as `testbin/uctmp_*` and 0-byte files in formats that may not be empty) are swept outside `index.tsv.lock` (`grace_ms = 0` when no peer CAS session is live, `60 s` otherwise) and folded into `removed_files`/`removed_bytes`.
  **On request**: `--drop-ssa` (the `ssa/<key>.ssa` texts, the primary CAS artefact of Wasm32 builds, kept by default;
  `ssa/<key>.syms` and `ssa/<key>.reach` sidecars stay, because `--profile` builds require `.syms` and reachability runs require `.reach` to avoid `REBUILD_REACH`), `--drop-testbin` (linked test executables in `testbin/`;
  reusable `testbin/<okey>.o` objects, `testbin/<okey>.reach` sidecars and `testmeta/` entries stay, excluding transient and `uctmp_*` leftovers), `--drop-testmeta` (`testmeta/`), `--drop-testres` (`testres/`, cached pure-test passes, kept by default), `--drop-bin` (`bin/`).
  With `testmeta/` and reusable test objects (`obj/*.objs` chunks or `testbin/<okey>.o`) both kept, a later run skips checking and emitting the package (0 QBE) and only relinks;
  any edit to test sources, dependencies or compile-time inputs misses `testmeta/` and recompiles.
  Under `index.tsv.lock` every unpinned row loses its files in the dropped buckets;
  a row left with no bytes on disk leaves `index.tsv`, a partly dropped one is re-sized, then unindexed regular files of those buckets go (symlinks are never followed or removed, user files outside the bucket allowlist are never touched). `--used-since <unix-seconds>` then keeps only the working set: every unpinned row whose `last_access_ms` is older than that moment leaves `index.tsv` with its files (every `pionc` run that used a row, hit or miss, sets its `last_access_ms` when the run finishes, and restoring a cache archive does not change it), so a job can pass the time it restored the cache to drop what that run did not use;
  a run that skipped some steps loses their rows, which the next run recompiles.
  `--max-mb <N>` (non-negative) then LRU-evicts unpinned rows exactly like `pionc cache prune` until the recorded bytes fit;
  `--max-mb 0` evicts every unpinned row whatever its size (0-byte rows included). `--locks` takes comma-separated `pion.lock` / `pion.toml` paths (a `pion.toml` contributes its explicit git `rev`s plus the `pion.lock` beside it), closed over the `pion.toml` / `pion.lock` found in the cached checkouts of kept revs at every `(rev, in-repo dir)` reached — the repository root, each locked or declared `subdir` (a later path to another `subdir` of an already-kept commit is still scanned) and in-repo relative `path` dependencies;
  every `checkouts/<rev>` / `sparse/<rev>` (40-hex SHA-1 or 64-hex SHA-256) whose rev is not referenced is evicted with its `.ro`/`.used` markers through the `pins.flock` + `trylock(<co>.flock)` protocol of `cache prune` (live git pins are never evicted;
  unreadable live pins evict nothing;
  grace `$PION_GIT_PRUNE_GRACE_MS`, default `0`). A listed lockfile that is missing or fails to parse, or an empty `--locks` list, is an error before anything is removed.
  `--json` prints one line `{"ok":true,"action":"pack-ci","cache_dir":…,"git_dir":…,"before_bytes":…,"after_bytes":…,"removed_dirs":[…],"removed_files":…,"removed_bytes":…,"dropped_index_rows":…,"adopted_index_rows":…,"index_bytes":…,"used_since":N|null,"working_set":{"kept_entries","kept_bytes","removed_entries","removed_bytes"}|null,"max_mb":N|null,"evicted_entries":…,"failed_evictions":…,"kept_git_revs":…,"pruned_git_revs":…,"git_busy_skipped":…}` (`before_bytes`/`after_bytes`: on-disk bytes of the CAS tree plus the git cache tree when it lives outside it;
  `removed_files`/`removed_bytes`: every file removed by any step, `--max-mb` evictions and pruned checkout trees included;
  `removed_dirs`: the cleared targets — `pins`, `ssa_tmp`, `ws_stage`, `priv_obj`, `inflight`, `ssa`, `testbin`, `testmeta`, `testres`, `bin`, `git/repos`, `git/repos-v2`, `git/trash`, `git/checkouts`, `git/sparse` — that shrank or disappeared;
  `kept_git_revs`: distinct revs still checked out);
  errors exit 1 with `{"ok":false,"error":…}`. Text mode prints a four-line summary.
- **`pionc cache key [--slot <name>] [--locks <p1,p2,...>] [--cc <path>] [--prefix <str>] [--json]`**: a deterministic CI cache key `<prefix>-<slot>-<os_arch>-<pion_id>-<cc_abi>-<locks_hash>` and its `restore_prefix` `<prefix>-<slot>-<os_arch>-<pion_id>-<cc_abi>-` (editing a lockfile changes only `locks_hash`, so a restore by prefix still finds the previous cache). `--slot` defaults to `default`, `--prefix` to `pion-cas-v1`;
  both must match `[A-Za-z0-9._-]+`. `os_arch` comes from the in-process host detection (`linux-x64`, `linux-arm64`, `linux-riscv64`, `darwin-arm64`, `darwin-x64`, `win32-x64`, `win32-arm64`). `pion_id` = first 16 hex of SHA-256 over `<label>\t<sha256 of content>` lines for the running `pionc`, the resolved `qbe` and `libpionrt.a` (all required) and, when resolved, `libpionrt_simd.a`, `pion_wasm_rt.mjs` and `pion_wasm_rt_web.mjs` (labels, not paths, so a relocated identical toolchain keeps its id). `cc_abi` = first 16 hex of SHA-256 over the C compiler's `--version` output (`--cc`, else the same driver resolution as builds: `$CC` / platform default;
  `cc:none` when the default driver is absent, an error when `--cc` is missing or fails) plus, on a macOS host, `xcrun --show-sdk-version` (an MSVC `cl.exe` driver, which prints its version banner only on stderr, contributes the SHA-256 of the driver binary instead);
  runner image metadata such as `ImageVersion` is never read.
  `locks_hash` = `none` without `--locks` (an empty `--locks` list is an error), else first 16 hex of SHA-256 over the deduplicated, byte-sorted normalized paths (as given, so run it from the repository root) with each file's content SHA-256;
  a missing lockfile is an error.
  Text mode prints only the key (`KEY=$(pionc cache key --slot linux --locks pion.lock)`);
  `--json` prints `{"ok":true,"prefix":…,"slot":…,"os_arch":…,"pion_id":…,"cc_abi":…,"locks_hash":…,"key":…,"restore_prefix":…}`.
- **Relocatable Zero-Env Layout & Default Target `"."`**: `pionc` locates itself via `argv[0]` / `$PATH`, resolves every symlink on that path (`pion_fs_canon_path`, falling back to the path as found;
  relative, absolute and multi-hop links) to the real executable, and resolves `<prefix>/bin/{pionc,qbe}`, `<prefix>/lib/{libpionrt.a,libpionrt_simd.a}`,
  and `<prefix>/share/pion/{pion_wasm_rt.mjs,runtime/{pion_rt.{c,h},pion_math.c,pion_simd.c,pion_simd_strip.c,pion_simd_f32.c,pion_simd_bytes.c,pion_simd_crc32.c}}` automatically without requiring `PION_*` environment variables (while still honouring explicit env overrides and in-tree `out/`). Optional Native RGBA8 SIMD runtime lookup order (disabled on `wasm32`,
  Windows MSVC ABI, or non-linking `--emit-obj`/`--emit-staticlib`/`--emit-ssa`/`--emit-asm` builds, which emit self-contained scalar QBE SSA fallbacks): `$PION_RT_SIMD_LIB` (`0` or `none` disables) → `dirname(rt_lib)/libpionrt_simd.a` → `dirname($PION_RT_LIB)/libpionrt_simd.a` → (host target only) `<exe_dir>/../lib/libpionrt_simd.a` → `<exe_dir>/libpionrt_simd.a` → `out/libpionrt_simd.a` → `../out/libpionrt_simd.a`,
  verified against the target object format before linking ahead of `libpionrt.a`. When `check`, `build`, `run`, `test`, `fmt`,
  or `doc` is invoked without a path argument and the current directory contains `pion.toml` or `src/`,
  the target defaults to `"."`. `pionc --help` / `-h` / `help` prints full usage to stdout and exits `0`;
  `pionc --version` / `-V` / `version` prints `pionc 0.1.0 (<host_target>, abi <abi_rev>, self-hosted) git_rev=... compiler_id=... qbe_src_id=...` (or `{"version":"0.1.0","target":"...","abi_rev":"...","git_rev":"...","compiler_id":"...","qbe_src_id":"..."}` with `--json`, where `abi_rev` comes from `pion_compiler_abi_rev()`).
  `git_rev` defaults to the empty string so unrelated commits leave the compiler image and its `host_fp` cache entries unchanged.
  Release packaging may set `PION_EMBED_GIT_REV=1` when building the CLI runtime to embed a clean checkout's full lowercase Git HEAD (40 or 64 hexadecimal digits).
  Dirty or non-Git builds still report an empty string, and the revision never enters the semantic compiler id.
  `compiler_id` and `qbe_src_id` are the semantic compiler and resolved QBE source identities below.
  Unavailable fields are empty strings.
- **`pionc update [--json] [pkg] [dir]`**: re-reads the registry entry of every registry dependency (or only `pkg`;
  `[dev-dependencies]` entries included, rewritten in their own table), drops its lock pin, re-resolves every git dependency to its newest target ref, rewrites `pion.lock` and type-checks the workspace;
  prints `{"ok":true,"action":"update","packages":[{"name","ref","from","to","updated":bool}]}`. Updating a path dependency is an error;
  a failed resolution or a workspace that no longer checks restores `pion.toml` and `pion.lock` (`"check"` carries the diagnostics).
- **`pionc init [--template hello|cli|service|invar-app] [--json] <dir>`**: scaffolds a package named after the directory (`[a-z0-9_]`) using the chosen template (default `hello`: a zero-dependency `pion.toml`, `src/main.pion` printing a greeting and `main_test.pion`, runnable on every target including `wasm32`;
  `cli`: standard-library dependencies only (`ioerr`, `json`, `os`, and `cmdtest` under `[dev-dependencies]`, so it builds offline), `[test] build_bin = true`,
  `src/main.pion` with hand-written dispatch (`greet [name]`, `cwd`): options anywhere before `--` and none after it, an unknown option a usage error that names it,
  `-h`/`--help` and `-V`/`--version` (`let VERSION : String = pkg_version()`) on stdout with exit `0`, a `--json` switch for results (a `#derive(Json)` enum `Output` written by `json::to_string`,
  e.g. `{"greeting":"Hello, world!"}`) and for failures after a successful parse (`{"error":...,"kind":...}` on stderr, `kind` from `ioerr::kind_name`),
  output through `os::stdout_write_str` with a closed reader not an error, exit `1` on failure and `2` on a usage error (text on stderr with the usage line, even with `--json`),
  `main_test.pion` (`parse_args` and `render` directly, then the built executable through `std/cmdtest`) and `README.md`,
  which says when to move the parsing to the registry `cli` or `cli_lex` package (executable size and cold build time of the same program three ways) and points to `docs/cli-guide.md`,
  as the last line `init` prints does;
  `service`: adds `src/worker.pion` with `scope`/`spawn`/`Channel`;
  `invar-app`: dual-thread GUI skeleton with `src/protocol.pion`, `src/worker.pion`, `#render_thread`-guarded `src/view.pion`, `src/main.pion`, `main_test.pion`). The result passes `check`, `test`, `run` and `fmt --check` as is;
  JSON output includes `"template"`. Refuses to overwrite existing files or accept unknown template names.
- **Cross-package traits, generics, and `.pionstub` `#feff` summaries**: an imported package's `impl Trait for Type` is registered under `pkg::Trait::pkg::Type` (built-in targets such as `Int` stay unqualified), and impl symbols use the package-local trait/type names, so definitions and cross-package calls link.
  Packages with `pub` generic fns, generic `impl`s or `pub` generic `#derive(Json|Show)` types emit `.pionstub` preserving generic bodies, reachable private helpers (including those `#json(default = ...)` expressions reach),
  and default-argument expressions while folding non-generic bodies to `{ panic() }` except cross-package-inlinable bodies (skipping `.pionstub` only for tiny packages with explicit `pub` generic fns or generic `impl`s and `< 4` non-generic functions/methods,
  where importers load directly from source;
  generic `#derive` types alone never skip it), and export their package-prefixed internal functions and constants at the QBE level so cross-package monomorphized bodies link cleanly while `types.pion` still enforces `E_PRIVATE_SYMBOL`. Right after any `// @pion-uses-handles <mask>` header comment,
  `.pionstub` also embeds sorted, sparse `// @pion-feff <fkey>|<flags>|<written_fields>||<masks>` compiler-only lines recording transitively resolved intra-package effect summaries (empty `<callees>`;
  borrow-safety + non-escaping aggregate/closure parameter masks for exported non-generic functions and closure masks for unbounded generic HOFs;
  omitted entries are fail-closed opaque).
  The aggregate mask (`a<n>`) is closed over same-package calls: a parameter passed unchanged as a positional argument to a non-generic free function of the same package keeps its bit when that callee's mask has the bit for that position and both declare the same type name, iterated over the whole package (private functions included) for at most 3 rounds, the depth the PIR mask follows;
  a call through a name bound by a parameter, local, pattern or closure parameter, from inside a closure or a default argument, with a `mut` or named argument or a different argument count, or through a name a bare call resolves to first (`StringBuilder`, `Map`, `Some`, `Ok`, `Err`, a package constant, an extern function or a re-export) keeps the one-hop result;
  a function whose kept bits depend on itself through such calls (direct or mutual recursion) keeps its one-hop masks and is never used as a callee.
  When the package was type-checked (the stub of a checked build, or an importer reading the checked package's sources, which takes the same masks), each `a<n>` is the union of that syntactic mask and the typed PIR mask the package's own calls use (`pir_get_agg_noescape_mask`: methods, inline enum payloads, flat array literals, flat `Array` / value-key `Map` copies and the `#feff` masks of its own dependencies), run on each exported or kept function whose syntactic mask leaves an immutable stack aggregate parameter unproven and on the same-package callees it reaches within 3 calls whose own mask does (type-checked and non-generic, bodies longer than 16 statements included);
  `a<n>` also covers immutable `StringBuilder` parameters, and Wasm32 consumers filter that bit out via `!g.target_wasm` (never stack-allocating `StringBuilder`);
  a long callee's mask is the one found so far, starting from the syntactic one, deepest callees first, over at most 3 rounds;
  a direct self-recursive call keeps a parameter's bit when passed unchanged in the same parameter slot (with no `mut` outputs, type arguments, or dictionaries), while swapped slots, duplicate slots, and mutual recursion keep no bit.
  The borrow part of each line (`A` flag and `<written_fields>`) comes from the type-checked PIR of the dependency: for every non-generic function, private ones included, whose body the type checker actually checked, the bounded Tarjan summary of `borrow_oi.pion` (`borrow_oi_rel`, heap-only effects) maps `A:*`/`G:*` to `A` and `F:<Type>.<field>` to the union of field names (at most 12);
  generic, unchecked, external, dynamic, unknown or over-budget callees, `M:` effects and `!T` give an opaque entry.
  A stub that carries such summaries starts them with the provenance line `// @pion-feff @pir-v1`, which must be its first `// @pion-feff` line.
  Every line must be in the canonical encoding the compiler writes (`format_feff_effect_line`: flags in `FAEC` order, no fields after `F`, identifier keys (`name` or `Type::name`) and fields, at most one `a<n>` then one `c<n>` mask with `n > 0` in decimal without leading zeros), with unique keys, no callees and no `E`/`C` flags.
  A stub whose header is missing or of another version, or that has a duplicate key, grants no cross-package borrow permission (every entry is opaque):
  only the noescape masks of its uniquely keyed lines are kept, and a duplicated key keeps none.
  A stub with any non-canonical line (a header anywhere but first included), a callee list or an `E`/`C` flag keeps no entry and no mask at all, so a key with one canonical and one malformed line never keeps the canonical one.
  Inside the bounded Tarjan summary a cross-package callee reached only through another callee stays `!T`: the summary of a package never extends to its own cross-package dependencies.
  A stub re-emitted from a parsed stub writes the header only if the parsed stub was trusted.
  Parsing is strictly gated on the `.pionstub` filename suffix so comments in `.pion` source files cannot spoof summaries, and re-emitting a stub from a parsed `.pionstub` preserves those lines without inspecting `{ panic() }` placeholder bodies.
  A stub also records a `// @pion-mut-global c:<name>` mark for each retained private lookup candidate written or escaped in the defining package, so imported generic bodies use the same global layout and reads as source builds.
  Private layout marks are omitted from `.pionsig` and from stubs that drop the binding.
  After the `// @pion-mut-global` lines, sorted `// @pion-pure <fkey>|P[R]` lines record the `L_UNUSED_RESULT` purity summaries (§5.6) of the stub's pure `pub` and kept private non-generic functions and methods (`P` pure, `R` every return value fresh), computed from source when the stub is emitted;
  they follow the same `.pionstub`-only parsing and round-trip rules, absent entries are impure, and they are lint-only: `drv_stub_hash` hashes the stub without them.
  Then a `// @pion-no-runtime-init` line, when the package initializes no constant of its own at run time (§1, top-level `let`; computed from source when the stub is emitted, kept on round-trip):
  importers leave its `init_consts` out of theirs and out of `main`.
  It follows the same `.pionstub`-only parsing rule, its absence fails closed (the call stays), and since it changes importers' code `drv_stub_hash` hashes it.
  Last come `// @pion-derive-imports <Type>|<alias>,...` lines (sorted aliases, `.pionstub`-only, kept on round-trip, hashed): for a `#derive(Json|Show)` type of a multi-file package whose file has fewer imports than the merged stub, they list that file's import aliases (after the stub's alias renames), and the stub's re-expansion picks the provider among those only, so a sibling file importing another provider package is not `E_DERIVE_AMBIGUOUS_PROVIDER`;
  single-file packages and packages without such types get none.
  A final optional `// @pion-diagnostic-bytes N` header counts the bytes after a separate `// private diagnostics` line at the end of the declaration body.
  The suffix holds only name-only private free functions and top-level bindings (including their `#thread_local` attributes) that are unreachable from retained declarations.
  The compiler keeps them in the parsed stub for `E_PRIVATE_SYMBOL` diagnostics.
  Unchecked packages and packages exporting internals never use this suffix.
  Private inherent methods and names matching local or re-exported enum constructors remain in the body because private lookup can take precedence over a trait method, callable field or constructor.
  A private binding that shares a name with a function (including an extern function) and a private function that shares a name with a binding also stay in the body.
  Value lookup prefers the binding and call lookup prefers the function.
  The checked `.pionsig` records these lookup dependencies as sorted `// @pion-shadow fn:[Receiver::]name`, `// @pion-shadow let:name` or `// @pion-shadow extern:name` comments, ignored by the API reader.
  This includes private extern declarations without bodies when they shadow a binding or constructor.
  `stub_codegen_text` excludes the diagnostic header and suffix only after checking the length, delimiter and declaration syntax.
  An invalid boundary or suffix keeps the entire stub in the key.
  Setting `PION_STRICT_STUB=1` turns any `.pionstub` round-trip parse failure or unexpected empty stub on a package with `>= 4` non-generic functions into a hard `E_INTERNAL_STUB` error instead of falling back to an empty stub,
  and so does a stub that does not type-check as dependents load it (the package's own imports, `.pionstub` path), which without it every dependent would silently drop for the package's source;
  `PION_STRICT_STUB=1` checks freshly emitted stubs without altering normal CAS keys, so gate runs should use a fresh `PION_CACHE_DIR`.
  Position directives: a `.pionstub` carries a `/*@loc <line> ["<file>"]*/` directive in front of the nodes whose source position non-`--profile` code generation can write:
  `panic` / `abort` / `debug_assert` calls and `debug_assert` statements, and the binary and compound-assignment `/ % << >>` that `#verify` checks (in `#verify` / `#verify_opaque` bodies, and in every default-argument and `#json(default = ...)` expression, which expand into their callers), skipping width-independent safe integer literal right-hand sides (`1 <= d < 128` for `/ %`, `0 <= d < 8` for `<< >>`).
  Of the positions an importer takes from an upstream's `.pionstub` into non-`--profile` code, code generation is the only reader, through one function (`qbe_resolve_loc`): a node of an upstream stub maps through its directive (a `#derive`-synthesized span through its origin column), and a stub node without one is the compiler error `E_INTERNAL_STUB_LOC`, never its stub line (a lowering-synthesized node without a source span, such as a dead `panic("unreachable")` branch, reads none);
  a node of an upstream read from its sources (cold builds, `--profile`) is named after its most specific owning package root, matching its directive.
  So an edit that moves no marked node of a carried body (a comment or a line above a generic function that reports no position, below every reported position, or in a non-generic body) keeps the stub, and with it every importer's key.
  Conservative boundaries: the stub does not depend on the build mode or target types, so moving a `debug_assert` that `--release` erases, or a `#verify` `/ % << >>` with a non-literal constant, a wider-type-only safe constant (`>= 128` for `/ %`, `>= 8` for `<< >>`, or negative), or a floating-point operand, still changes importers' keys.
  A `--profile` build's importers always read their upstreams' sources (`.syms` and sample sites need every function's and statement's position), and their keys hash those sources (`drv_stub_hash`).
- **Cross-Package Incremental Isolation**: `pionc check` CAS keys depend on upstream packages' `.pionsig` SHA-256 hashes including lookup shadow names (never upstream function bodies or `.pionstub` `// @pion-feff` lines), while downstream codegen CAS keys (Native `.o` and multi-package `--target wasm32` `.ssa`/`.wasm`) also incorporate upstream `.pionstub` content hashes (`drv_stub_hash`, which leaves out the lint-only `// @pion-pure` lines and validated diagnostic suffixes) so body edits that leave `pub` signatures, inlined bodies, and resolved `// @pion-feff` summaries unchanged still yield 100% CAS hit, whereas edits that flip an exported function's resolved `#feff` summary automatically invalidate downstream codegen without spurious `pionc check` misses.
- **Incremental `pionc check` & Multi-Package `wasm32` CAS**:
  - `pionc check [--jobs <n>] [--package <name>|-p <name>]... [--exclude <name>]... [path...]` and `pionc check --fix` cache clean packages' `.pionsig` and `.pionstub` in `$PION_CACHE_DIR/sig/` keyed by `(pkg_sources, upstream_.pionsig_hashes, "check", self_fp)` (using only the running `pionc` binary fingerprint without probing `qbe`/`libpionrt.a`). Packages that emit diagnostics or depend on an errored upstream are never cached.
    With `--include-tests` a clean test view (production plus `*_test.pion` files) is remembered under its own key `(pkg_sources + test sources, test closure .pionsig hashes and aliases, "check-tests", self_fp)`, except when its files make compile-time builtin requests;
    it never changes a production key, so `check` and `check --include-tests` share every production entry.
    Multi-package workspaces execute cache-miss type-checking across up to `min(jobs, cpu_count, 16)` in-process worker threads (auto-sized by unchecked source volume (~32 KiB/worker) and effective DAG width (`1` when `remaining_bytes / max_crit_bytes < 1.5`,
    else `ceil(remaining_bytes / max_crit_bytes)`) up to `min(cpu_count, 8)` by default via affinity-aware critical-path DAG scheduling that pins dependent chains to warm workers and guards against unamortized cold-worker stub re-parsing,
    spawning zero threads on warm full-hit / 1-miss / narrow serial-chain / tiny / `--jobs 1` runs) while emitting byte-identical diagnostics in deterministic topological order regardless of `--jobs`. Multiple manifest directory arguments from the same enclosing workspace are coalesced into a single workspace load and parallel DAG check,
    emitting diagnostics in strict CLI target-slot order without duplicating shared dependencies;
    repeatable `-p`/`--package` and `--exclude` filter target packages (including transitive dependencies of selected packages) and reject unknown package names.
    Mixing `pion.toml` package directories with bare `.pion` files is rejected.
  - Multi-package `pionc build --target wasm32` caches each package's `.pionsig`/`.pionstub`/`.ssa` in `$PION_CACHE_DIR/{sig,ssa}/` and the final `.wasm` binary (including `wasm-opt` identity when active) in `$PION_CACHE_DIR/bin/wasm_<key>.wasm`, skipping `emit_wasm_from_ssa` and `wasm-opt` on binary CAS hit when `--emit-ssa` is not requested.
    Setting `PION_TRACE_CAS=1` logs `[cas-check]`, `[cas-wasm]`, and `[cas-wasm-bin]` HIT/MISS lines to stderr.
- **Demand-Driven Constant Initialization Planner Diagnostics**: `compute_const_init_plan_from_pkg_tc` runs a demand-driven BFS over `#cdep` seeds and reachable local function summaries (with fail-closed fallback to full emission) that produces the exact same 5-field `ConstInitPlan` (`order`, `has_cycle`, `cycle_path`, `plan_hash`, `has_ambiguous_method`) as full emission without changing `.pionsig` formats.
  Three opt-in debug environment variables govern CLI runs:
  - `PION_SIG_VERIFY_DEMAND=1`: runs both the demand-driven planner and the full planner on every package checked/built and panics immediately on any 5-field mismatch;
    on a package signature summary CAS hit (`fsum:`, below) it also recomputes the summary from the unit signature texts and fails the build on any difference.
  - `PION_SIG_FORCE_FULL=1`: bypasses the demand-driven planner and runs the full planner directly (for A/B timing comparisons); it also skips the package signature summary CAS lookup (`fsum:`).
  - `PION_SIG_TRACE_DEMAND=1`: emits `[sig-demand] pkg=<name> stage=<0..3> scanned=<k>/<n> fallback=<reason>` summary lines to stderr at process exit.
- **Compile diagnosis** — `pionc build --diag-compile=<path.json>` (or `PION_DIAG_COMPILE=<path.json>`) writes a bounded JSON report (`"schema":"pionc.diag.compile.v1"`) to a separate path after the build.
  The option takes precedence over the environment.
  `wall_ms` covers the driver build.
  The critical-path view reports observed serial phases and the phases of the last completed measured native unit.
  On the native unit paths the gaps between adjacent measured phases on the driver thread are recorded as `cas_prep` before the unit wave and `cas_post` after it;
  they hold path checks, source prehashing, CAS lookups and CAS writes (signature sidecars and package summaries).
  A multi-unit native build that compiles missed units in parallel reports `parallel_wave`: its wall time and offsets (`ms`, `start_ms`, `end_ms`), the mode (`fork` for copy-on-write emit processes, `thread` when units emit on the driver thread, including `PION_NO_FORK_EMIT=1`, `serial` for a lone unit), the QBE worker count (`workers`), forked emitters (`emitters`), missed and measured units, the fork setup and chunk pin/publish time inside the wave (`fork_setup_ms`, `pin_ms`), and the emit, inline-RC and QBE time summed over every measured unit (`cpu_emit_ms`, `cpu_rc_ms`, `cpu_qbe_ms`);
  otherwise it is null.
  With a wave, the last unit's `emit`/`inline_rc`/`qbe` lie inside it and are shown but not counted again, so the counted phases, `cas_prep`, `cas_post` and the wave never exceed `wall_ms`.
  A manifest workspace build adds the stage `ws_load` (loading the workspace and its dependency graph) and, on native targets, `ws_cstub_plan` (the `c_sources` CAS lookups and the start of their parallel runner before the package DAG), `ws_embed` (the objects of compile-time blobs) and `ws_cstub_finish` (waiting for or compiling the `c_sources` and resource objects);
  stages a build did not run are null, and a stage that fails is still recorded up to the failure.
  Its `parallel_wave` is the package DAG plus, on native targets, the QBE left after it, closed on success and on failure alike.
  `mode` says how packages were emitted: `ws_fork_pool` when any went to the copy-on-write fork pool, otherwise `ws_workers` when any went to a spawned worker process, otherwise `ws_serial` (all on the driver thread, including a warm build that compiles nothing);
  `workers` is the peak of concurrent package and QBE workers over the DAG and the QBE after it, and 1 when only the driver thread worked;
  `emitters` is the largest fork pool size (0 without one).
  Its units are the packages that compiled (dispatched and their SSA ready), each with `emit_ms` from dispatch to SSA ready (front end, emission and inline RC as the driver observed them, `inline_rc_ms` 0) and `qbe_ms` from SSA ready to its last object: when that object came from the QBE after the DAG, its end is when the sequential QBE published it, or when the whole parallel QBE pool did;
  a Wasm package has `qbe_ms` 0.
  Driver gaps before the wave count as `cas_prep` and after it as `cas_post` (on Wasm up to the Wasm stages, which are measured on their own);
  `workspace_objects` (native only) remains the overview total of the native stages and the wave and is not counted, so the counted phases still never exceed `wall_ms`.
  Without `--diag-compile` none of this is timed or allocated.
  Unattributed wall time includes scheduling, CAS, and boundaries without measurements.
  The top five units are ranked by measured work; each also reports when its emission started and its QBE finished (`start_ms`, `end_ms`, from the driver's start).
  Package-mode paths expose package-level CAS decisions;
  the monolithic Wasm path reports that it runs codegen before its final artifact check.
  A null phase indicates it was skipped or not measured on that path.
  CAS reasons are stated only where cache metadata supplies evidence, including source changes and dependency signature changes when the prior unit action can be reconstructed;
  `profile_syms_missing` counts units a `--profile` build found cached without their `ssa/<key>.syms` sidecar and recompiled (`PION_CAS_TRACE=1` adds `reason=profile_syms_missing` to the `MISS` line).
  Racy stat reads are counted separately because forced hashing can still yield a CAS hit.
  The setting does not enter cache keys.
  Report publication reserves explicit build outputs, explicit input paths, and target-directory manifest/lock/source names (`pion.toml`, `pion.lock`, `*.pion`, matching filesystem case/normalization rules after resolving parent symlinks), bounds display labels so every emitted report stays under 64 KiB, opens and exclusively locks an existing regular file first (no-follow) to validate prior `pionc.diag.compile.v1` ownership and refresh it in place (checking `RLIMIT_FSIZE`, guarding `SIGXFSZ` on POSIX, and performing best-effort rollback to the validated prior report if write/truncate fails), and only when absent atomically creates a new file via a short sibling temp file and no-replace link/move;
  it refuses to overwrite any build output, symlink/reparse point, directory, read-only entry, or other existing file (exiting non-zero while still emitting any underlying build error). Other IO read/write failures (including `RLIMIT_FSIZE` limits or unverified name-equivalence probes when creating a missing report path) emit a warning and leave the build result intact.
- **Wasm size diagnosis** — `pionc diag wasm-size <file.wasm> [--diff <old.wasm>] [--what-if-cut <name|#index>] [--json]` emits bounded JSON.
  Section sizes include encoded section headers.
  Function self size includes the code-body size field and body.
  Retained size is the sum of that wire size over the function's dominator subtree, applying a synthetic root to exports, start, and conservatively every address-taken function.
  The reported path prefers the shortest direct-call chain from an export/start, falling back to an address-taken root.
  Cut size is a code-body estimate for removing the root and its exclusively reachable callees.
  It excludes section layout changes, rewriting callers, and data.
  Diff uses names (and occurrences for duplicate names), export/import names if available, or indices in stripped modules.
  An unsupported instruction encoding yields a structured error instead of a partial graph.
- **Native size diagnosis** — `pionc diag native-size <bin> [--diff <old>] [--top <N>] [--max-bytes <N>] [--json]` inspects ELF64, Mach-O 64-bit and PE32 / PE32+ (Windows x64 / ARM64;
  `format` `"pe32"` / `"pe32+"`) native executables offline (PE, read with the same bounds-checked reader as `diag deps`, so every structural check of §6.1's PE row applies, plus: a COFF symbol table pointer and count both zero (stripped) or both set, a string table whose size field is at least 4 and lies inside the file, long names inside it, auxiliary records inside the table, and `ImageBase + RVA + size` without 64-bit overflow — any other shape is an error, never a smaller report;
  sections at `ImageBase + RVA`, executable = `IMAGE_SCN_MEM_EXECUTE` / `IMAGE_SCN_CNT_CODE`, function symbols from the COFF symbol table that MinGW links keep — storage class external / static in an executable section, auxiliary records skipped — bounded by the next symbol of their section, `symbol_bounds: "next_symbol"`;
  a PE without a COFF symbol table — any Zig / `lld` link, with or without `--strip`, since Zig's link step never keeps one — gets a sections-only report with `"analysis":"partial"` and a `reason` pointing to the Linux / macOS build of the same program or a MinGW-linked PE for per-package attribution;
  rejecting fat Mach-O, stripped binaries without `.symtab`/`LC_SYMTAB`, truncated headers, or out-of-bounds file-backed sections — including Mach-O file-backed sections at offset 0 — with structured errors;
  `-h`/`--help` with `--json` emits `{"ok":true,"usage":...}`). `text_bytes` sums all executable sections (ELF `SHF_EXECINSTR`, Mach-O `S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS` covering `__TEXT,__text`, `__TEXT,__stubs`, and any additional executable sections, overflow-checked). Function symbols are collected across all executable sections;
  on Mach-O 64-bit, `LC_FUNCTION_STARTS` (when present) bounds each symbol so stripping local symbols (`strip -x`) does not cause preceding functions to absorb hidden functions (`symbol_bounds` reports `"exact"` for ELF64, `"func_starts"` for Mach-O with `LC_FUNCTION_STARTS`, or `"next_symbol"` when estimated without `LC_FUNCTION_STARTS`). Intervals are clamped to enclosing merged executable sections, exact-range aliases keep the highest-priority symbol (`pion_*` over non-`pion_*`, global over local), and overlapping/nested intervals only attribute uncovered bytes so `attributed_code_bytes <= text_bytes` always holds.
  In a single report, symbols are classified by exact raw canonical package ID decoded from Pion's reversible package-mangling prefix (`packages[].pkg` preserves the raw ID verbatim so neither literal `__<8hex>` names like `app__deadbeef` nor same-named multi-version dependencies are ever truncated or merged;
  packages ending in `__<8hex>` also report `"base_name"` for the stripped prefix), plus `<root>` (root-package user functions, methods, `impl` trait methods, `init_consts`/`init_chunk_*` helpers), `<synthetic>` (compiler-generated type `drop`/`freeze`/`eq`/`vtable`/`mono`/`wrap` and `__pion_ol_*` helpers without a package prefix), `<pkg> (native)` (the standard library's C glue: a function defined in `std/<pkg>/csrc` — read from the sources next to `pionc`, by name since executables do not record which object a function came from;
  a name several packages define goes to the package of the nearest C glue around it, `<std native>` when none decides), `<runtime>`, and `<external>`.
  A closure (`pion_clo_<h>_<n>`, `<h>` the hash of its defining function's symbol) is counted in the package of the function or closure that defines it, found by hashing every symbol of the executable.
  `init_consts_body_bytes`, `init_consts_body_fns`, and `top_init_consts_bodies` measure **only** the direct `.text` body bytes of `init_consts` / `init_consts_*` / `init_chunk_*` / `ic_*` / `icp_*` functions (excluding code or data transitively retained solely via `init_consts` roots). Raw symbol and section names are UTF-8 sanitized (invalid bytes replaced by U+FFFD) before JSON serialization.
  `--diff <old>` performs joint two-phase pairing strictly across packages with attributed `.text` symbols in both reports (guaranteeing `sum(diff.packages[].delta_bytes) == attributed_code_bytes - old_attributed_code_bytes`;
  if a relocated package has zero attributed `.text` symbols on either side, e.g. manually stripped, symbol-level references to its old vs new hash remain distinct): Phase 1 matches identical raw package IDs verbatim;
  Phase 2 pairs only remaining unmatched `__<8hex>` packages whose `base_name` is unique on both sides (handling relocated dependencies and virtual-workspace member moves without disturbing unchanged same-named dependencies), keying each Phase 2 pair by its new-side canonical raw package ID so diff package keys remain strictly unique even when a root package shares the same `base_name`, and applies that exact old→new package-hash remap solely at package-qualifier positions (`pion_pkg_*`, `0P(a, b)`'s first component, and explicit `pkg::` prefixes in `0P`'s second component and `0N`) when computing `top_symbol_changes` (never rewriting unqualified type/item names or suffixes after `::` such as `Shape__deadbeef`).
- **Compiler Fingerprint**: every build computes two fingerprints, the semantic `front` (`compiler_fp`, below) and the image-bound `host_fp = sha256(PION_COMPILER_ABI_REV | qbe_size | libpionrt_size | salt)`, where `salt` = `selfid:<image_id>|objpol:k1a-v6(|as:<as_flags>||iosver:<ios_ver>)[|mver:<macos_ver>][|nodir:1|ascc:<driver>[|sdk:<sdkroot>]][|seh][|extsimd[:<simd_sha256>]][|qsha:<qbe_sha256>][|rsha:<rt_sha256>]|$PION_CACHE_SALT` (`|iosver:<ios_ver>` replaces `|as:<as_flags>` on direct-obj `ios_arm64` / `ios_sim_arm64` builds so CAS keys track `PION_IOS_DEPLOYMENT_TARGET` / `IPHONEOS_DEPLOYMENT_TARGET` without spawning `xcrun`;
  `mver` is the effective macOS deployment version — `MACOSX_DEPLOYMENT_TARGET` when set, else host `SystemVersion.plist`, normalized to `major.minor[.patch]`, clamped to ARM64's `11.0` floor, read independently of `CC`/`LIBRARY_PATH`, and shared across `qbe --obj --macos-ver`, `clang -cc1as`, `cc -c`, `cc` link, and `ld` on `arm64_apple`;
  `nodir`/`ascc` disambiguate assembler-fallback object mode whenever direct object emission is inactive, including `PION_NO_DIRECT_OBJ=1` or `--emit-asm`;
  `extsimd` records external `libpionrt_simd.a` linkage together with its streaming content SHA-256 digest in `host_fp` so linked executables (`nativebin:`, `testbin:` executables) — and `.o`/`testmeta:` entries when `front` falls back to `host_fp` — invalidate whenever `libpionrt_simd.a` changes (workspace DAG builds omit `extsimd` from `front` and instead store any native package whose emitted SSA touches one of the 27 external SIMD symbols under its mode-scoped `K_ext`/`K_scalar` slot, keeping SIMD-free packages shared on `K0` across linked and `--emit-staticlib` builds, while single-package and test-object paths keep a mode-scoped semantic fingerprint);
  `qsha`/`rsha` are streaming content SHA-256 digests of `qbe_bin` and `rt_lib` via `pion_cli_sha256_file` (`qbe_bin` resolved once: `$PION_QBE` or the default `qbe` as a bare name is looked up in `PATH`, and every `qbe` run uses that same file;
  fail-closed: a file that exists but cannot be read stops the build with `E_CACHE_FP`, one that does not exist becomes `|qbe:absent:<path>` / `|rt:absent:<path>`, under which no `qbe` run or link can produce an entry, and an unreadable linked `libpionrt_simd.a` is `E_CACHE_FP` too)) using the running `pionc` binary's image identity (`pion_cli_self_image_id`: Mach-O `LC_UUID` on macOS, ELF `NT_GNU_BUILD_ID` on Linux, or PE headers + CodeView GUID and age on Windows;
  without a UUID, build ID or CodeView record, hash the executable once per process as `macho:sha256:<hex>`, `proc-exe:sha256:<hex>` or `pe-img:<timestamp>:<image-size>:<checksum>:sha256:<hex>`, retaining the metadata fallback if hashing fails;
  falling back to `self:<pionc_size>:<pionc_mtime_ms>` only when no image identity is available, plus target assembly policy flags such as `-Wa,-mbig-obj` on `amd64_win`) and `PION_COMPILER_ABI_REV` is currently `pionc-v0.47`.
  This revision extends the wide `sret` convention of `pionc-v0.44` to a non-packed POD `val struct` `S` with `n` fields (`1..=4`), none of which require RC or have type `Unit`.
  A function returning a non-packed `Result[S, E]` or a null-niche `Option[S]` writes `Ok` or `Some` as `(tag, field_0, ..., field_{n-1})` in the caller's `(1 + n)`-word `%__sret` buffer.
  `Err` writes the tag and its payload, and `None` writes only the tag.
  When a `match` produces a non-escaping, immutable, non-packed POD `val struct`, each arm that reaches the join copies its fields directly into a scope-pooled immortal stack slot.
  The C runtime grows by 0 B.
  Previous revisions include `pionc-v0.46` (monomorphized generic functions also use the concrete return type's `sret` convention, including through function-value wrappers, with equality dictionaries following the ordinary arguments.
  Bare type parameters and direct `Ok` or `Some` parameters eligible for RC class sharing keep their previous ABI so that one shared symbol never mixes niche, ordinary and wide returns);
  `pionc-v0.45` (the `sret` returns of `pionc-v0.40`–`pionc-v0.44` extended to static methods, whose first parameter is not `self`, of non-generic `impl Trait for T` blocks, e.g. `Int::read_json` and a derived `T::read_json` returning `Result[T, E]`:
  the impl method takes the leading `l %__sret` pointer, and every direct call, monomorphized `T::m(...)` included, passes one;
  receiver methods keep the boxed return their `dyn Trait` vtable wrappers call, as do methods of generic impls, with 0 B C runtime delta);
  `pionc-v0.44` (wide `sret`: a concrete non-packed `Result[(A, B), E]` / `Result[(A, B, C), E]` or a null-niche `Option[(A, B)]` / `Option[(A, B, C)]` whose tuple is not packed and whose `2..=3` elements are non-RC words (integers, floats, `Bool`, `Char`, packed values) returns through a `(1 + n)`-word `%__sret` buffer instead of a boxed tuple:
  `+0` holds the tag (`Ok` / `None` = 0, `Err` / `Some` = 1), `Ok` / `Some` store element `i` at `+8 + 8 * i`, `Err` stores its payload at `+8`, and `None` stores only the tag, so a callee returning `Ok((a, b))` / `Some((a, b))` allocates nothing;
  every reader of a word past the tag (copy into `%__sret`, boxing, release of an RC `Err` payload) branches on the tag first, so `None` / `Err` never read `+16` / `+24`;
  a call site whose destination only feeds `match` / `is` / `?` / `return` keeps the buffer in a scope-pooled raw stack slot and matches it in place (an `Ok((x, y))` pattern reads the elements, an `Ok(t)` binding is a borrowed pointer into the buffer whose escape falls back as below, and `let (x, y) = f()?` reads the elements straight from the buffer), for 0 heap allocations;
  any other non-escaping use narrows the buffer to the scope-pooled stack `Result` of `pionc-v0.40` holding a boxed tuple (a niche `Option` to its boxed tuple), and escaping call sites and function-value wrappers box the tuple (and the `Result`), the same allocations as before, the tuple through one call of a unit-local helper (`wide_tup<n>`, and `wide_opt<n>` for a whole niche `Option`;
  inline under `--profile`, keeping each allocation's site);
  a `let mut x : Option[(A, B[, C])]` with integer / `Bool` / `Char` elements in a function returning such an `Option`, set only to `None` / `Some((..))` / `Some(t)` and otherwise read by `match` (tuple or wildcard payload patterns) or rebuilt where read as a value (`return x` included), becomes a `Bool` tag plus one `mut` local per element, so reassigning it in a loop allocates nothing;
  0 B C runtime delta);
  `pionc-v0.43` (caller-stack `sret` ABI extended to concrete boxed `Option[T]` (every `T` that is neither null-niche nor packed, e.g. `Option[UInt64]`, `Option[Int64]`, `Option[Double]`, `Option[Result[..]]`, `Option[Enum]`):
  it shares the `Result` `(tag, payload)` layout as `(Unit, T)` with `None = 0` and `Some = 1`, so callees store `(tag, payload)` into `%__sret`, non-escaping call sites pass a scope-pooled immortal stack object, and escaping call sites and function-value wrappers box `Some` / return the shared `None` constant;
  non-escaping locals built by `if`/`else` chains of `Ok`/`Err`/`Some`/`None` (inlined callees included) live in one headerless native (24 B immortal Wasm32) stack slot whose RC payload is moved in by the taken branch and released by tag at scope exit, and a non-escaping `Map::get` result writes its `Some` into a stack slot, for 0 heap allocations across Native and Wasm32, with 0 B C runtime delta);
  `pionc-v0.42` (caller-stack `sret` ABI extended to non-generic, non-trait, non-`extern "C"` functions returning concrete non-packed `val struct`s of `1..=16` fields:
  the callee takes a leading `l %__sret` pointer, forwards raw `%__sret` directly through tail calls, materializes a fresh heap box lazily only at return exits that construct a new value or copy a local stack aggregate when `%__sret == 0`, passes through an existing heap/immortal value directly with zero allocation and zero copy when `%__sret == 0`, writes or blits fields into `%__sret` when non-null, and returns `l` pointer to the result;
  non-escaping call sites pass a scope-pooled immortal stack object (`flags = 11` for pure-scalar fields, recycled after `last_use` in straight-line blocks,
  and `flags = 3` with per-RC-field scope drops for RC-bearing fields) keyed by `(tag, flags, words)` for 0 heap allocations across Native and Wasm32, with 0 B C runtime delta);
  `pionc-v0.41` (P1 value-identity separation and single-`l`-register packing for `<= 8 B` pure-scalar `val struct`s and pure-scalar tuples: naturally-aligned `1..=8 B` pure-scalar `val struct`s and tuples pack canonically with zero padding bits into a single 64-bit `l` register across Native and Wasm32 with `0` heap allocations and `0` RC traffic,
  compact `1 B`/`4 B`/`8 B` `Array`/`FixedArray`/`ImmArray` storage (`2..3 B` rounded to 4-byte stride), zero-alloc packed `Option[Packed<=4B]` and `Result[Packed<=4B, Packed<=4B]`,
  direct register `vmap` keys including IEEE-754 float-bearing packed keys, single-instruction `ceql` equality when float/custom-`Eq`-free and register-only field equality otherwise,
  bitwise `physical_equal` value identity while plain `struct`s keep 100% heap pointer identity, and `0 B` C runtime delta);
  `pionc-v0.40` (caller-stack `sret` ABI for non-generic, non-trait, non-`extern "C"` functions returning concrete small tuples of arity `2..=8` or concrete non-packed `Result[T, E]`: the callee takes a leading `l %__sret` destination pointer and returns void, storing tuple slots `0..n-1` or `(tag, payload)` directly into `%__sret` without heap allocation, forwarding `%__sret` through tail calls/blocks/`if`/`match` and TCO loops;
  callers destructuring `let (a, ...) = f(...)` or branching on `Result` via `?`/`match`/`if let`/`is`/`unwrap_or`/`is_ok`/`is_err` pass a raw `alloc8` stack buffer for 0 heap allocations and 0 container RC traffic across Native and Wasm32, while escaping calls and first-class function-value wrappers materialize a fresh boxed object preserving `physical_equal` identity, with 0 B C runtime delta);
  `pionc-v0.39` (unboxed 64-bit packed `Option[S32]` and `Result[S32, E32]` for `<= 32`-bit non-object scalar and payload-less enum payloads: `Option[S32]` encodes `None` as `0L` and `Some(v)` as `(1L << 32) | u32_bits(v)` across `Unit`/`Bool`/`Byte`/`Int8`/`Int`/`UInt`/`Char`/`Float` while `Option[UnitEnum]` keeps `0L`/`1..=N`, and `Result[S32, E32]` encodes `Ok(v)` as `u32_bits(v)` and `Err(e)` as `(1L << 32) | u32_bits(e)` when both `T` and `E` are `S32` or `UnitEnum` — zero heap allocation, zero RC traffic, uniform 64-bit `l` ABI across Native, Wasm32, containers, closures, and monomorphized generics, single-instruction `ceql` equality when neither payload carries `Float` or custom `impl Eq`, and 0 B C runtime delta);
  `pionc-v0.38` (unified header-driven native drop & deep-freeze via `PION_FLAG_DROP_MASK` (`0x1000`, raw 64-bit RC slot bitmask in `hdr->drop_fn` passed in `type_tag` high bits) and `PION_FLAG_DROP_OPS` (`0x2000`, `const PionTypeOps { drop, freeze }` for `vmap` and `>= 63`-slot objects): `pion_destroy`, `pion_rc_freeze`, and `pion_rc_immortalize` traverse RC slots directly at runtime, eliminating per-type native `$pion_freeze_*`, `$pion_freeze_clo_*`, `$pion_drop_slots_*`, `$pion_drop_enum_*`, `$pion_drop_opt_obj`, `$pion_drop_res_*`, and `$pion_drop_dyn` helpers, restoring compact 16B closures and full `_ZO`/`_ZD` canonicalization for generic closure-creating functions, adding adopt-if-frozen on mutable struct field assignments, and keeping Wasm32 output byte-identical);
  `pionc-v0.37` (native heap closures with RC/cell/generic captures carry `PION_FLAG_CLO_FREEZE` (`0x4000`), store a deduplicated `$pion_freeze_clo_*` hook at payload `+8`, and shift captured slots to `+16`;
  `pion_rc_freeze` and `pion_rc_immortalize` invoke that hook so closures moved or stored inside cross-thread containers recursively deep-freeze every captured value, nested closure, and mutable cell;
  `is_cell` writes adopt into frozen cells, generic functions creating native closures opt out of `_ZO`/`_ZD` canonicalization so per-type deep-freeze helpers stay exact, and native composite `const` initializers deep-freeze before immortalization);
  `pionc-v0.36` (static compile-time data initialization for top-level literal `let` constants across all backends;
  chunked `init_consts` helpers for packages with `> 16` runtime constants;
  Wasm32 demand-driven dead pure-constant elimination via private `$pion_icp_*` helpers preserving exact topological order for live pure and impure constants;
  single-threaded Wasm32 freeze elision across `qbe_ensure_freeze_fn`/`qbe_emit_adopt_if_frozen`/`qbe_emit_deep_freeze` with `_ZD`→`_ZO` and array-mutation `canon_mono` relaxation;
  Wasm32 `.bss` trailing zero-data partitioning and compact `[uleb128 len, utf8...]` packed static string table unpacked in `start` for modules with `>= 8` immutable string literals (`<= 256 B` each, keeping large blobs unpacked to avoid inflating initial linear memory pages);
  stage-scoped Wasm32 IR release plus `--one-caller-inline-max-function-size=100` in `wasm-opt -Oz` with legacy fallback;
  `pionc-v0.35` compiler-only hot-path RC elision with zero C runtime changes: projects heap `TStruct`/`TTuple` fields directly in `qbe_emit_index_on` for `container[idx].field` without transient `pion_rc_inc`/`pion_rc_dec` on the element,
  borrows non-shadowed immutable top-level `let` globals across `qbe_try_emit_borrowed_arr_elem`, `qbe_can_borrow_place`, `qbe_try_emit_borrowed_place`, `qbe_try_emit_borrowed_field_chain_ext`,
  `qbe_emit_arg_maybe_borrow_ext`, and `qbe_emit_index` (restricting global argument/chain/inline-closure borrowing to immutable fields and `ImmArray` elements,
  with mutation guards on mutable struct fields and `EStructLit` spread overrides), and enables release `inline_native_rc_ssa` whole-function RC fast-path expansion for compact direct self-recursive functions with `eff_insts <= 128` and `rc_count <= 8`;
  `pionc-v0.34` adds Perceus in-place reuse for dead/self-reassigned/temporary native non-generic struct updates `Struct::{ ..d0, ... }` when single-threaded and uniquely owned with matching `drop_fn` — skipping heap allocation, untouched-field copies, and untouched-field `rc_inc_mask` while releasing only overridden RC slots via `pion_rc_dec_mask`, toggleable via `PION_J2_DISABLE=struct_reuse` — and optimizes single-threaded frozen-object paths in `pion_rc_mask` and `pion_rc_freeze` in `runtime/pion_rt.c` to avoid external RC fallback calls and atomic RMW when `g_pion_mt == 0`;
  `pionc-v0.33` compiler-only cross-block/loop RC borrow elision and reset batching with zero runtime C changes: records `#idx_obj` container types in `types.pion` and consults `#eq_op`/`#idx_obj` + `SForIn` traversal in `qbe_scan_fw_expr`/`qbe_scan_fw_stmt` so interprocedural read-only and self-recursive array/field stability analysis stays precise when custom `Eq` impls exist;
  upgrades `EIndex(EField(...))` local borrowing to `last_use`-bounded interprocedural array/field stability with chased owner-slot pinning and scope-wide `borrow_owner_slot` propagation, relaxes heap-object array-element borrowing without flat-POD interior pointers, borrows safe `SForIn` iterables, `EIs` scrutinees, and `TTuple` fields, batches contiguous pure-constant struct field resets with `>= 2` RC slots into 63-slot chunked `$pion_rc_dec_mask` calls on native targets, and adds bounded strictly-forward dominated cross-block pure-read RC pair cancellation in `inline_rc.pion` toggleable via `disable_mask & 128`;
  `pionc-v0.32` adds runtime bitmask batch RC helpers `pion_rc_inc_mask` and `pion_rc_dec_mask` in `pion_rt.c` / `pion_rt.h`: native `$pion_drop_slots_<key>` emits 63-slot chunked `$pion_rc_dec_mask` calls for chunks with `>= 3` RC slots, and native `EStructLit` borrows `..base` and suffix-safe RC field initializers to batch increments into chunked `$pion_rc_inc_mask` calls while keeping Wasm32 and `--profile=rc` exact;
  `pionc-v0.31` generalizes constant literal array `.rodata`/data tables in `qbe.pion` to all scalar types (`Int`, `UInt`, `Char`, `Int64`, `UInt64`, `Double`, `Float`, `Byte`, `Int8`, `Bool`) and `String` with threshold `>= 8` elements and inferred element types, emits `hlt` after non-exhaustive match `$pion_panic` traps, extends `SAssign(EField)` / `SCompoundAssign(EField)` receiver evaluation to use borrow elision when the RHS cannot alias-mutate or release the receiver, and skips redundant `$pion_rc_immortalize` calls on already-immortal static top-level constants;
  `pionc-v0.30` tracks same-array element loads in straight-line basic blocks across `qbe_scan_stmts_canon_unsafe` and `qbe_emit_stmts` so rewriting an element back into the exact same array without an intervening call, control-flow merge, or array rebinding skips the redundant `adopt_if_frozen` / `$pion_freeze_*` call, allowing `arr_remove` and all `sort_*` generic helpers to canonicalize under `_ZO`/`_ZD` across all backends;
  `pionc-v0.29` replaces per-use heap closure allocation in `qbe_alloc_fn_value` for zero-capture named function values with deduplicated static immortal closure headers `$__pion_clo_env_fn_*_hdr` carrying `PION_FLAG_NAMED_FN` (`0x8000` in header `flags`) and the canonical target function symbol at payload offset `+8`,
  pins those targets in native `ssa_dedup` and Wasm32 dedup passes, and adds a pointer-equality-first canonical-target fallback in `physical_equal` for `TFn` / `TParam` so non-generic functions,
  inherent methods, `extern "C"` functions, and zero-capture polymorphic generic instantiations incur zero heap allocation/RC and preserve `physical_equal` identity within and across packages/units on Native and Wasm32,
  while per-unit monomorphized generic instantiations remain unit-local and `%tp_*`-capturing generic closures stay heap-allocated;
  `pionc-v0.28` tightens native release `inline_native_rc_ssa` selectivity: small hot SCCs `<= 12` blocks, compact inner loops in larger SCCs `<= 8` blocks and `<= 40` eff_insts, `large_fn_site_cap = 6`, direct compact loop callees `<= 48` eff_insts with no 1-hop cascade, giant unbranched SCC exemption restricted to `> 24` blocks, and removes cold non-loop small-function expansion;
  `pionc-v0.27` adds intra-module native QBE SSA identical-function deduplication in `inline_native_rc_ssa`, folding non-exported functions including generics and closure bodies across up to 6 bottom-up rounds with lexer-aware symbol rewriting in functions and data sections, toggleable via `PION_J2_DISABLE=ssa_dedup`;
  `pionc-v0.26` canonicalizes monomorphization keys for unbounded, eq/op/map/sync/verify-free type parameters instantiated with non-flat, non-POD, non-vmap RC-niche heap object types under the injective `_ZO` / `_ZD` representation class tags so identical-layout generic method bodies share a single specialization across all backends;
  `pionc-v0.25` restricts flat inline `Array`/`FixedArray`/`ImmArray` element storage strictly to explicit `val struct` declarations so plain `struct`s are always 8B pointer-stored with stable `physical_equal` identity, and unifies `#derive(Eq)` / `impl` signature parsing in `summarize_file_sigs` and `parse_pionsig`;
  `pionc-v0.24` added Wave AA3: non-generic structs and niche enums drop through the canonical file-local `$pion_drop_slots_<key>` helper, removing the exported `$pion_drop_struct_*` and tagless `$pion_drop_enum_*` symbols, and tagged enums without RC fields allocate with a null drop function;
  `pionc-v0.23` added CLBG Track P1: declaration-level 2-variant null-niche `enum` representation with `0` unit variant, tagless `payload_offset = 0` payload variant, boxed `Option[NicheEnum]`, and Wasm32 P47-A `$pion_drop_enum_*` slot-mask recognition;
  `pionc-v0.22` added Wave K1-A Windows COFF per-symbol sections + `.linkonce one_only` + same-section jump tables + `-Wa,-mbig-obj`, Mach-O text `.subsections_via_symbols`, MinGW `-Wl,--gc-sections` / MSVC `/OPT:REF /OPT:NOICF /INCREMENTAL:NO`, and `c_sources` `-ffunction-sections -fdata-sections` / `/Gy /Gw`;
  `pionc-v0.21` added first-class immutable `Send` sequence type `ImmArray[T]`;
  `pionc-v0.20` added Wave J4b Cargo-style `package = "..."` dependency aliases, source-hashed canonical package IDs `canon_id`, alias-aware CAS keys, and `E_DUPLICATE_C_SYMBOL`;
  `pionc-v0.19` added unboxed 1-based `l` representation for non-generic payload-less enums + zero-alloc null-niche `Option[UnitEnum]`;
  `pionc-v0.18` added compact 4-byte `Array`/`FixedArray` slots for `Int`/`UInt`/`Char`;
  `pionc-v0.17` added Phase 35-A second-class `mut` parameter slot-pointer ABI, `#verify` runtime checks and `#verify` marks in `.pionsig`;
  `pionc-v0.15` added Phase 27-C1 cross-package monomorphization private lookups, generic closure `%tp_T` capture, native `Map[Int, V]`/`Map[Int64, V]`, and `#derive(Eq)`), ensuring compiler/backend upgrades — including a rebuilt `pionc`, `qbe`, or `libpionrt.a` even when byte sizes are unchanged — automatically invalidate stale cache entries.
  The semantic `front` fingerprint keys every artefact whose bytes the host C toolchain cannot reach: `cas_compute_key`, `cas_compute_unit_key`, the `.usig` prefix, `fsum`, QBE chunk objects, test objects (`testobj_v4`) and `test_src_key` / `testmeta:`;
  `check-v1` and Wasm32 (`wasm32-v3`, `wasm32-test-v1`) use the running `pionc`'s semantic identity alone (they never run `qbe`).
  `front = sha256(PION_COMPILER_ABI_REV | 0 | 0 | v2|semid:<pion_cli_compiler_id>|qsrc:<qbe source id>|objpol:k1a-v7(|as:<as_flags>||iosver:<ios_ver>)[|mver:<macos_ver>][|seh]|$PION_CACHE_SALT…)`:
  `pion_cli_compiler_id` is `v1:<link id>:<runtime source id>`, the link id (`pion-cli-link-id-v2`) being the SHA-256 over the target and the content digest of every object `pionc build` linked into this `pionc` (a QBE data object `$pion_cli_link_id` it adds only to the pure-Pion link of a `pionc` — against exactly `libpionrt_cli.a`,
  from Pion objects alone, with no `[link]` library, framework, search path, rpath, object, flag or C++),
  and the runtime source id the SHA-256 of the sources `scripts/build-runtime.sh` archives into `libpionrt_cli.a` (`pion_rt.h`, `pion_prof.h`, `pion_rt.c`, `pion_math.c`, `pion_cli.c`,
  and `pion_simd.c` with its `pion_simd_*.c` members when the tree has them), compiled into `pion_cli.o` (none when `PION_RT_EXTRA_CFLAGS` is set: it can pull in inputs the hash does not see,
  so such a `pionc` keys on its image);
  on Windows the zero link-id fallback is a separate archive member, used only when the preceding objects supply no link id;
  the QBE source id is the SHA-256 of `vendor/qbe/**/*.{c,h}` and `config.h` that `scripts/build-qbe.sh` compiles into `qbe` (`pion_cli_qbe_src_id`; the script takes no other compile input but `CC`).
  None of them depends on the C compiler, linker or libc that built `pionc`, `qbe` or the runtime: the same compiler sources bootstrapped on Ubuntu 24.04 (GCC 13.3, binutils 2.42, glibc 2.39) and Ubuntu 26.04 (GCC 15.2, binutils 2.46, glibc 2.43) emit byte-identical `.pionsig`, `.pionstub`, `usig`, `fsum`, SSA, QBE direct objects, test objects and Wasm32 modules (QBE's `qsort` comparators are total orders), and only `c_sources` objects and linked executables differ.
  `as`, `iosver`, `mver` and `seh` stay in `front`: they follow the target and the environment (`MACOSX_DEPLOYMENT_TARGET`, `--sysroot`), and `mver` / `iosver` reach the Mach-O build-version load command of direct objects;
  `extsimd` is excluded from `front` for workspace DAGs and applied per package only when emitted native SSA touches a `libpionrt_simd.a` symbol (`cas_tag_key(front, sha256("extsimd-v1|<0|1>|<front>|<base_key>"))`, checked after `K0` locally and remotely), while single-package and test-object paths wrap `front` via `cas_tag_key(front, sha256("extsimd-fp-v1|<front>"))` when linking `libpionrt_simd.a`.
  The content hash of `libpionrt_simd.a`, `qsha`, `rsha`, the sizes and `selfid` stay in `host_fp` only.
  `front == host_fp` (the image-bound behaviour) whenever the running `pionc` has no `pion_cli_compiler_id` (a seed or stage linked by hand, a `libpionrt_cli.a` not built by `scripts/build-runtime.sh`), `qbe` has no source id, or objects go through an external assembler (`nodir`).
  `host_fp` keys everything the host C toolchain decides: executables' input keys (native, `benchbin` through the workspace link key) and `testbin` executables (and any `front`-keyed entry when `front == host_fp`);
  `drv_bin_key` adds the content hashes of `libpionrt.a` / `libpionrt_simd.a`, link options and the link context (`linkctx:k1a-v5`), and the content-cutoff link key keeps `pion_cli_self_image_id`.
  Every entry a host C tool produces keys on that tool's real identity, never its name or argv alone — `drv_c_toolchain_id`: the argv head, the version probe (`--version` / `zig version` output, else the binary's path, size and mtime) and the system header / SDK environment (`SDKSettings.json` hashes, `SDKROOT`, `DEVELOPER_DIR`, include-path variables) of the driver actually resolved (`CC`, `PION_ANDROID_CC`, the Android NDK clang, Zig, a cross GCC, Apple clang): `c_sources` (`cstub-v5`, the same three parts), the link context (`linkctx:k1a-v5`;
  Apple's direct `ld` adds its path, size and mtime), `libpionrt_prof.a` (`rt_prof_v4`), cross-target runtimes (`pion-rt-cross-v6`), `rc_sources` (`rc-v3`: the RC tool and driver, sibling files, recursive local includes and literal resource files by content, falling back to linking by compiled resource digest for unresolved inputs) and objects assembled by an external assembler (`|asid:` in `nodir`).
  The objects `pionc` writes from its own SSA next to a build (`v1/prof_bm` for `--profile`, `v1/cliid`) key on the build's `front` and the chunk policy, like every QBE chunk.
  So relinking `pionc` from changed sources misses every front key, rebuilding `qbe` from changed sources misses every native object key (`check` and Wasm32 still hit), and rebuilding only the runtime misses only executables and test binaries;
  `pionc doctor --json` `cache_fp` lists every input of both fingerprints.
  Every key derived from `front` records that class where it is derived: `front` starts with the tag `p` (`p` and 64 lowercase hex), and `cas_tag_key` tags a key only when the fingerprint it comes from is such a verified semantic fingerprint (alone or followed by `|…`), never by its first letter, so an ABI fallback such as `pionc-v0.41` stays untagged.
  Tagged keys are `cas_compute_key`, `cas_compute_unit_key`, `.usig` via the fingerprint prefix, `fsum`, chunk objects, the embed `K1` and blob objects and Wasm32 modules no `wasm-opt` processed (`p<64 hex>` file names);
  untagged keys — `host_fp`, the external-assembler and image-bound fingerprints (then `front == host_fp`), every host-tool product, Wasm32 modules `wasm-opt` processed, and every entry of an older `pionc` — are host class.
  A key of an entry a host tool shaped derives from a host fingerprint, never from `front` with the tag dropped: a final Wasm32 module (workspace, single-file, `bench`) that `wasm-opt` processed keys on the running `pionc`'s image (`pion_cli_self_image_id`, as before this split) with the optimizer's identity, so another `pionc` image never reuses it, while the raw module keys on `front`.
  The tag changes no hit or miss: it only marks the entries of the tagged key functions above, and an untagged key is not by itself host-derived (single-file raw Wasm32 modules, test objects and the supplementary objects key on `front` without it).
  `scripts/check-invariants.sh` (§11) fails when the tag is produced or read anywhere else, `cas_tag_key` stops deciding through `cas_fp_is_semantic`, a key function stops deriving through `cas_tag_key`, or `cas_tag_key` is given anything but a plain fingerprint variable that the hashed expression contains.
  That last rule is syntactic: the variable, or a `let` alias of it, must be in `cas_tag_key`'s second argument or written (`write_string`) into the `StringBuilder` whose `to_string()` that argument hashes.
  A compile-time blob's data object (`include_bytes` of at least 4 KiB) keys on its generator: `front` when QBE writes it directly, `host_fp` (with the assembler's `asid`) otherwise.
  Known limits of host-class keys, as before this fingerprint split: they bind what can be probed — the version output, SDK files and include variables — which does not identify every input of a host tool's output.
  Two drivers with one path and one `--version` output but other default flags (e.g. a GCC wrapper switching `-g0` to `-g1`) share the key of `libpionrt_prof.a`, C objects and executables and can reuse each other's bytes, and a header a custom `-include` in `PION_RT_EXTRA_CFLAGS` pulls into a cross runtime is not part of its key.
  With the same `CC`, changing `AR` alone still shares the key of `libpionrt_prof.a`.
  Cross runtimes additionally bind the selected archiver (§6.1).
  The CI cache key (`pionc cache key`) keeps binding the toolchain contents and `cc_abi`, so host-class entries are isolated across runners exactly as before.
  Neither fingerprint changes emitted SSA or objects (the link id is a separate data object of `pionc`'s own link), so the bootstrap fixed point is unaffected.
  An object's content digest (`cas_link_id_obj_digest`) is its SHA-256, except that a Mach-O object leaves out the `minos` / `sdk` of its `LC_BUILD_VERSION`: that is the deployment target of the host that built `pionc` (its macOS version unless `MACOSX_DEPLOYMENT_TARGET` is set), not code, and the macOS version a `pionc` compiles `arm64_apple` for is `mver` above, taken where it runs (iOS targets take `iosver`).
  v1 hashed those bytes too, so the same commit built on macOS 15.8 (a CI runner) and on macOS 27 had two link ids.
  No other host fact reaches these objects: QBE's Mach-O writer emits no other version or time field (`ntools` 0), its COFF headers write `TimeDateStamp` 0 (Windows `pionc` has no link id anyway), and its ELF objects carry no `.comment` or note with contents (`.note.GNU-stack` is empty).
  `scripts/check-linkid-host.sh` builds `pionc` under two deployment targets on one macOS host and requires one `front`.
  Official `darwin-arm64` toolchains (per-commit and release) target macOS 12.0 independently of the runner so the linker can use chained fixups and avoid the extra lazy-binding stubs of an 11.0 link.
  Packaging checks the extracted executables, every runtime archive member and a freshly linked demo for an `LC_BUILD_VERSION` macOS minimum of at most 12.0.
  This does not change the 11.0 floor for source builds or the deployment target a user selects with `MACOSX_DEPLOYMENT_TARGET`.
  The link id depends on how the linked code is split into objects, not only on the code: `build --release` of `compiler/src` links one object per module, while the same build with `--emit-ssa` links the whole program as one object, so the two binaries have different link ids (a miss between them, never a wrong hit).
  Every official build of an installed or packaged `pionc` therefore runs `scripts/build-pionc-release.sh` (`build --release` from the checkout root, relative inputs, a fresh cache, no `--emit-ssa`): `scripts/build-release.sh`, `scripts/install.sh` and the per-commit toolchains of `scripts/ci-toolchain.py`, so one commit's release package, `build-release.sh` output and `install.sh --prefix` install (with or without `--no-bootstrap`) share `cache_fp.front`;
  the result does not depend on the checkout path, the number of cores or which fixed-point compiler drives the build, and `scripts/check-invariants.sh` (§13) rejects such a build anywhere else.
  `scripts/install.sh` installs that release compiler, built from the bootstrapped one, not the dev-built `out/pionc2` itself;
  `--no-bootstrap` skips only the bootstrap from the seed (it installs an existing `out/pionc_release`, or builds it from the bootstrapped compiler first), and `PIONC=<path>` installs the given binary as it is, outside this promise.
  On Windows (MSYS2 / Git Bash), `install.sh` bootstraps through `scripts/build-release.sh`, the Windows release job's entry in `release.yml`, with stage 2 built by `scripts/build-pionc-release.sh`.
  Regular Windows CI (`ci.yml`) runs `scripts/test-windows.sh`.
  In a clean checkout, `install.sh` and `package-release.sh` prefer a matching release verified by `build-release.sh` (fixed point and doctor).
  Its `out/.release-rev` records the revision, host OS, toolchain architecture and artifact hashes separately from `bootstrap.sh`'s dev build (`out/.built-rev`).
- Default directory: `$PION_CACHE_DIR` or `$HOME/.cache/pion/cas`
- **Decoupled dependency caches (`$PION_DEP_CACHE_DIR` / `$PION_GIT_CACHE_DIR` / `$PION_REGISTRY_CACHE_DIR`)**: git dependency mirrors/checkouts/sparse trees resolve in order `$PION_GIT_CACHE_DIR` → `$PION_DEP_CACHE_DIR/git` → `$PION_CACHE_DIR/git` → `$HOME/.cache/pion/git`;
  registry index mirrors resolve in order `$PION_REGISTRY_CACHE_DIR` → `$PION_DEP_CACHE_DIR/registry` → `$PION_CACHE_DIR/registry` → `$HOME/.cache/pion/registry`. `pionc cache stats` reports `git_cache_dir` and `registry_cache_dir`;
  `pionc cache clear` (without `--all`) wipes only build CAS buckets while preserving the decoupled dependency cache, whereas `--all` clears both.
  Because every CAS bucket and git checkout uses atomic staging + kernel file locks (`index.tsv.lock`, `pins/`, `*.flock`), concurrent `pionc` processes safely share `$PION_CACHE_DIR` and `$PION_DEP_CACHE_DIR` directly without per-job symlink directories.
- **Opt-in HTTP remote shared CAS (`$PION_REMOTE_CAS_URL`)**:
  - When `PION_REMOTE_CAS_URL` is unset or empty, remote CAS is 100% disabled (zero network calls, zero `curl` invocations).
  - When set to an `http://` or `https://` base URL (trailing `/` trimmed;
    URLs containing whitespace, quotes, backslashes, `?`, `#`, or control characters fail-open and disable remote CAS), multi-package workspace builds (Native and Wasm32) batch-fetch locally missing packages from `<base_url>/v1/pkg/<key>.pcas` and batch-upload newly built non-`embed` packages on completion.
  - Optional environment variables: `PION_REMOTE_CAS_TOKEN` (attaches `Authorization: Bearer <token>` exclusively via `curl -q --globoff --config -` over stdin so `~/.curlrc` is ignored, URL globbing is disabled, and the token never appears in `argv`, `ps`, temporary files, stderr, or traces;
    tokens containing control characters, quotes, or backslashes fail-open and disable remote CAS), `PION_REMOTE_CAS_READONLY=1` (permits `GET`, disables all `PUT` uploads), and `PION_REMOTE_CAS_TIMEOUT_MS` (per-request timeout in ms, default `5000`, clamped to `500..60000`, connect timeout `min(2000, timeout)`).
  - Any command invoked with `--offline` completely disables remote CAS (zero HTTP requests);
    sessions without an active local CAS pin lock (`pin.lock_handle < 0`) also skip remote fetches so unpinned files are never published into shared `$PION_CACHE_DIR`.
  - Each `.pcas` payload is a self-verifying binary bundle (`PIONCAS1\n`, `key <cas_key>\n`, `count <N>\n`, followed by `N` `<bucket> <filename> <byte_len> <sha256_hex>\n<raw bytes>\n` records, capped at 128 members and 128 MiB).
  - Before writing any file into `$PION_CACHE_DIR`, `pionc` verifies the magic header, exact key match, strict bucket (`sig`/`obj`/`ssa`) and filename whitelist (forbidding `.cmeta`/`.osha`, rejecting self-referential or duplicate chunk keys and `objs-v2` manifests when splitting is disabled, and verifying every chunk's size/SHA-256 without overwriting conflicting local chunk objects), and every member's SHA-256;
    corrupted or untrusted bundles are discarded fail-open and compiled locally.
  - All transport errors, timeouts, HTTP 5xx, 429, and 401/403 responses are fail-open and trip an in-process circuit breaker after 3 consecutive failures (HTTP 404 is a normal cache miss and never trips the breaker).
  - `PION_CAS_TRACE=1` emits `[cas-remote] GET HIT|MISS|ERR`, `PUT OK|ERR`, and `circuit-open` diagnostics without ever printing tokens.
- Layout:
  - `sig/<sha256>.pionsig`, `sig/<sha256>.pionstub`
  - Native workspace builds outside profiling and canonical verification store sorted, unique weak specializations in `sig/<sha256>.monos` (`monos v1` then one symbol per line). A consumer skips definitions from eligible ancestors and keys on their list hashes.
    A dependency qualifies when the largest sum of intervening source bytes on a path to the consumer is positive and at least its own source size.
  - `ssa/<sha256>.ssa` (persisted for Wasm32 targets and when `--emit-ssa` / `--emit-asm` or `PION_KEEP_NATIVE_SSA=1` is active;
    Native builds otherwise stage temporary `.ssa` files in kernel-locked per-process directories under `ssa_tmp/` and delete them immediately after `.o` emission, with stale directories from crashed processes reaped automatically on subsequent runs)
  - `obj/<sha256>.o`, `obj/cstub_<sha256>.o`, `obj/cstub_dep_<sha256>.deps`, `obj/rc_<sha256>.res`
  - `obj/<key>.osha` (`<stat fingerprint>\t<sha256>` of `obj/<key>.o`, part of the object's index entry): the link-level early cutoff key (`objs-v1`, `bin/` below) reuses an object's SHA-256 while its fingerprint (`dev`, `ino`, `size`, `mtime_ns`, `ctime_ns`, `pion_cli_stat_fp`) is unchanged;
    a republished object (rename over it) has a new inode.
    Objects changed less than 2 s ago (5 s with whole-second timestamps) and platforms without fingerprints (Windows) are always hashed and never recorded.
    A `.osha` is written only inside the `index.tsv.lock` critical section, after `index.tsv` was read, and recorded with its object's key (size including the sidecar);
    when the index cannot be written back it is put back as it was (removed when new, its previous content restored otherwise). A build that cannot take the lock or read the index hashes objects but adds no file to the CAS.
  - `usig/<fp16>_<src sha256>.{sig,stub,sigh[,fsig,fsigh,peff]}` (indexed as `usig:<fp16>_<src sha256>`;
    multi-file unit build path): a unit's lightweight signature text (`#sig-lite` when the unit declares any `fn` or `impl` method, omitting eager per-function `#fdep` rows while retaining declaration signatures, `#cdep`/`#cf*`, `#fnm`, `#feff`, and `#handle`;
    byte-identical to full signatures — including 0 bytes for comment-only units — when no functions/methods exist), its stub, and the SHA-256 of `.sig` (`.sigh`). Only when a package's `const` initializers actually require function-body dependency analysis (`summarize_file_sigs_try_lite` returns `None`) does Tier 2 lazily materialize full per-function `#fdep` signatures in `.fsig` alongside `.fsigh` (`sha256(.fsig)`, or `sha256(.sig)` for non-lite units), tracked under the same `usig:` CAS key and covered by pinning, LRU eviction, and orphan sweeping.
    In a package of two or more units, `.peff` holds the unit's type-checked PIR release effects (`#feff` rows of its genuinely checked non-generic, non-placeholder function bodies that the syntactic `#feff` summary would accept, with their exact same-package callees), behind a `peff2` header binding the compiler fingerprint, package, unit index and path, source hash and the declaration-environment `sigs_hash`, and closed by a SHA-256 of the body;
    each effect row must be in the canonical `#feff` encoding with a unique key, unique `name` or `Type::name` callee keys, at most 12 written fields and no `F`/`E`/`C` flag or noescape mask;
    an optional single `#mg B`, `#mg D` or `#mg BD` row records a checked thread boundary (`spawn`, `Channel.send`, `Mutex.new`, `Mutex.set` or `Mutex.unlock`), a declaration always in class 2, or both.
    A final optional suffix of `// @pion-mut-global <name>` rows lists strictly increasing identifiers of private lookup candidates written or escaped in this unit alone.
    A sidecar that fails any check is ignored and recomputed by checking that unit.
    The union of the suffixes determines private table ownership, and the digest covers the distribution across files even when several units write the same table.
    The diagnostic `#mg` row affects neither function effects nor object keys.
    Transitive conclusions are never cached: each build merges the per-unit rows in unit order, mixes their digest into the units' signature hash, and lets them authorize a borrow across sibling files only where the syntactic `#feff` summary agrees (a missing, cyclic or opaque record in either keeps the reference count).
  - `usig/<key>.fsum` (indexed as `fsum:<key>`): the package signature summary of the multi-file unit build path (`summarize_file_sigs`: `sigs_hash`, constant units, constant-initialization plan, cycle/ambiguity/`main` flags and function effects as `#feff` rows), a pure function of the package name and the ordered unit signature texts, keyed by `sha256("fsum-v2" | compiler_fp | pkg | unit count | every unit's .sigh or .fsigh)`. Cold builds pre-record `fsum:` under the `.sigh` key when `drv_cold_fsum_is_sig_safe` proves no function body can affect `ConstInitPlan`;
    an incremental build whose unit signatures are unchanged (no-op or function-body edits on Tier-1 packages, or body edits with unchanged `.fsigh` on Tier-2 packages) reuses it without loading cached signature texts;
    under `PION_SIG_VERIFY_DEMAND=1`, every hit recomputes the full summary from full `.fsig` texts and fails the build on any mismatch.
    The summary's last flag records whether the package has a bodied `extern "C" fn` (`#any_thread` or not: a signature row ending in ` { ... }`).
  - `usig/<key>.fsum` type-checked input set records (same `fsum:` index domain, own `tcset-v1` key tag): for a package with a bodied `extern "C" fn`, the exact text `tcset-ok-v1\n<key>\n` under `sha256("tcset-v1" | compiler_fp | pkg | signature environment | unit count | every unit's path and source sha256, each length-prefixed, in order)` (`drv_tcset_key`), published only by a cold build or the full prepare path after the whole input set passed a complete source type check, never by a selective check.
    An incremental build of such a package looks it up before any unit or link reuse: a missing, evicted, damaged or `PION_SIG_FORCE_FULL=1` lookup takes the full prepare path (`cli_prepare_qbe_units`, as for a constant cycle) and records it on success;
    a hit keeps the selective frontend, which parses every unchanged sibling in full when the package also has a non-`#thread_local` top-level `let`.
    Object keys are unchanged, and a hit costs one small record read.
    A package without a bodied C export also requires the whole-source record if its units collectively contain both a checked boundary and a mutable global (a class-2 declaration or a private write or escape).
    The compiler fills missing `.peff` rows in memory before deciding, including when the remaining units all hit.
    A missing record requires a successful full check before publishing new unit facts, objects or check records.
    This check supplements any generic-body record (§3) and uses the same whole-source key as for a bodied C export.
  - `hstat/<sha256(path list)[0..16]>.tsv` (`<path>\t<stat fingerprint>\t<source sha256>` rows, not indexed, removed by `cache clear`): source hashes of the multi-file unit build path (`paths.length() > 1`, skipped on single-file and `-e`/stdin builds) reused while a source file's fingerprint is unchanged;
    each source file's fingerprint is bound via pre-read and post-read `fstat(fd)` on the exact open file descriptor that read the source bytes (`pion_cli_read_file_with_fp`), and recorded/reused only when both snapshots match, `size == bytes_read`, and the file is non-racy, preventing concurrent writes or ancestor-symlink swaps from pairing a fingerprint with another file's bytes.
    Racy files (as for `.osha`) are hashed and not recorded.
    `PION_TEST_STAT_RACY_MS=<ms>` is an internal test hook overriding the 2 s window (`0` disables it).
  - `obj/<unit or pkg key>.objs` (checksum-bound `objs-v2` action cache on the multi-file unit build path and on Native direct-object workspace packages outside `--emit-obj`, indexed under the unit/package key: header `objs-v2\t<unit_key>\t<sha256("objs-v2|" + unit_key + "|" + body)>` followed by one `<chunk_key>\t<bytes>\t<sha256>` line per chunk in link order;
    `--emit-obj` isolates its single-object package key via `__pion_single_obj__:1` so mixed `--emit-obj` / `--emit-staticlib` / normal builds in a shared CAS never alter each other's artifact representation). A finished SSA of at least 4 MiB on a Native direct-object target (in a multi-file package with `main`, or any workspace package outside `--emit-obj`) is cut at function boundaries into QBE chunks: chunk 0 keeps every non-function line and all `data` items (starting functions in chunk 1 when non-trivial data is present so data edits do not shift function chunk boundaries);
    both local and exported functions are distributed across chunks in emission order targeting `[1.5 MiB, 3.0 MiB]` using content-defined function-name anchors (`(fnv1a64(name) & 63) == 0`, with a `3.0 MiB` pre-append cut threshold so an individual large function or data section may exceed `3.0 MiB`, and chunks resynchronize at the next shared anchor where both versions have reached the 1.5 MiB minimum chunk size after an earlier edit;
    runs without an anchor before the threshold fall back to the threshold cut), with each later chunk beginning with a copy of the `type` lines and local symbols exported under the reserved unit/package-unique hidden prefix `pion_pkg_u<8 hex of sha256(pkg|unit index)>_` (QBE keeps `pion_pkg_*` hidden on ELF and emits these private extern on Mach-O, so they stay out of the executable's export trie;
    profiles strip the prefix). Each chunk compiles to `obj/<sha256("chunk-v1|" + compiler/target/QBE-flag fingerprint + "|" + sha256(chunk SSA))>.o` alongside an unkeyed SHA-256 checksum-bound `obj/<chunk_key>.cmeta` integrity sidecar (`cmeta-v1\t<chunk_key>\t<bytes>\t<sha256>\t<checksum>`, recording the freshly compiled QBE output's size and SHA-256 under the chunk's own index key, pinned persistently and published under `index.tsv.lock`;
    when persistent pinning or locking is unavailable, compiled or warm-reused objects are staged inside a kernel-locked build-private directory under `priv_obj/` with their canonical `<key>.o` basenames — never published unpinned into shared `obj/`,
    cleaned on exit, and reaped by `pionc cache prune` after crashes). An unchanged unit/package is a hit through its verified `objs-v2` manifest after every listed object is pinned (or staged privately when pinning is unavailable) and checked against its recorded size and SHA-256,
    and a changed unit/package reuses an existing chunk only when its `obj/<chunk_key>.cmeta` verifies and matches the on-disk `.o` size and SHA-256 (missing, truncated,
    or bit-flipped chunks self-heal on rebuild even across package-key edits). Smaller units stay one chunk whose SSA is the unit's, byte-identical;
    smaller workspace packages stay a single `obj/<pkg key>.o`.
    `pionc test` uses the same chunking and `objs-v2` manifest for a test object of at least 4 MiB SSA under its test object key `<okey>` (§5.3), and `pionc bench` compiles such chunks privately without publishing them ("Profiler & bench CAS isolation" below).
  - `bin/<pkg>_<sha256>[.exe]` (indexed as `nativebin:<file>`;
    keyed — link-level early cutoff — by the SHA-256 of every linked object in link order (`objs-v1`) plus the running `pionc` image id, `$PION_CACHE_SALT`, and the runtime (`|rt:<rt_sha256>[|simdrt:<simd_sha256>]`)/options/toolchain suffix, not by input fingerprints: an edit that leaves every object byte-identical (a comment after the last code line, a `test`/`bench` block stripped from the build) reuses the cached executable, while anything that reaches codegen — including a shifted line baked into a panic/assert site — or a `pionc` upgrade / `$PION_CACHE_SALT` change relinks;
    this holds because no object's file name reaches the executable: QBE's ELF64 writers (`vendor/qbe/amd64/elf.c`, the ELF half of `vendor/qbe/arm64/macho.c`) head every object's locals with an `STT_FILE` symbol named `pion`, so GNU ld does not name them after the object's CAS-key file name (Mach-O carries no such entry without debug info, and LLVM's COFF linker adds none);
    `--profile` builds keep input keys because their merged `.syms` sidecar sits next to the executable;
    fail-closed linked native executable cache requiring safe whitelisted linker flags (on Windows targets, `-Wl,` tokens are also checked against the same pure MSVC flag whitelist such as `/subsystem:windows`, never `/libpath:`, `/defaultlib:`, or `@rsp`), no external `-L`/search paths, and only verified regular static `[link]` `objects` (single relocatable `ET_REL` / `MH_OBJECT` / COFF plain or `/bigobj` objects without `.idata`/`.idata$*` import tables, or plain `!<arch>\n` archives including MSVC `lib.exe` dual-`/` + `k<=2` `//` layout with bounds- and offset-verified linker members;
    keyed by content-only `sha256:<hex>` in order without host paths and read/validated once per `pionc` invocation, while GNU thin archives, linker scripts, fat Mach-O, `.res`, short/long COFF import libraries, `/GL` LTCG `ANON_OBJECT_HEADER_V2`, `ET_DYN`, `MH_DYLIB`, non-regular files, and unreadable files fail closed), on Linux/ELF no `LD_RUN_PATH`, and no object or `c_sources` member whose embedded linker directives (clang `#pragma comment(lib, ...)`: ELF `.deplibs`, Mach-O `LC_LINKER_OPTION`, COFF `.drectve`) name anything but a bare library name accepted under the same rule as `[link] libs` (not a path, archive/object file name, or a name shadowed by a file in the working directory, and no library name at all under a non-empty `LIBRARY_PATH`;
    any ELF `.linker-options`, non-`-l`/`-framework` Mach-O option, `.drectve` option other than `/DEFAULTLIB` and the inert `/EXPORT`/`/INCLUDE`/`/ALTERNATENAME`/`/FAILIFMISMATCH`/`/MERGE`/… set, or unrecognised object format such as LTO bitcode fails closed), checked for `build`/`run`, `test` and `bench` alike;
    a non-empty `LIBRARY_PATH` keeps the cache on POSIX targets only when every directory it makes the C driver search is proven (`drv_library_path_scan`; Windows bypasses):
    each `:`-separated entry (an empty one is the working directory), its GCC multilib siblings `<entry>/../lib`, `../lib64`, `../lib32`, `../libx32`,
    must be readable directories (a missing one is skipped, an empty listing counts as unreadable, and a library file the listing missed fails closed) holding no subdirectory named like a GCC target (a name with `linux`,
    `gnu`, `darwin`, `apple`, `musl`, `android` or `bsd`: GCC passes `<dir>/<machine>` and `<dir>/<machine>/<version>` to the linker and takes startup files and `specs` from them),
    no object file (`crt1.o`, `crti.o`, …), no GCC `specs` file and no library the driver links on its own (`libc`, `libm`, `libdl`, `librt`, `libpthread`, `libSystem`, `libgcc*`, `libclang_rt*`,
    `libcompiler_rt*`, `libstdc++*`, `libc++*`, `libunwind*`, `libatomic*`, `libssp*`, …: `.a`, `.so`, `.so.*`, `.dylib` or `.tbd`, names compared in lower case);
    for a `[link] libs` name they may hold no dynamic library or stub (`.so`, `.so.*`, `.dylib`, `.tbd`) and no archive whose name differs from `lib<name>.a` only in letter case (names compared in lower case;
    two `libs` names differing only in case bypass too), and every `lib<name>.a` must be a regular file (a FIFO, socket or device is opened non-blocking and rejected by `fstat`, never blocking) holding a plain `!<arch>\n` archive (not a GNU thin archive nor a text file GNU ld would read as a linker script) or a Mach-O universal file (`0xCAFEBABE` / `0xCAFEBABF`) whose every slice is one, slices inside the file past the header and not overlapping;
    each member is an object whose embedded linker directives name no library, the symbol index only as member 0 and the GNU name table `//` only as member 0 or 1, each once and neither holding an ELF or Mach-O object;
    the key (`|lpath:` after `|link:`) then records, per `libs` name in order, every such archive by entry index, directory and SHA-256 of its content (never its mtime or size), or `sys` when none is found, so editing, adding, removing or reordering a copy relinks while the same archives under other absolute paths share the entry, and each archive is read once per `pionc` process;
    on Windows, also bypasses caching when any of `LINK`, `_LINK_`, `CL`, or `_CL_` is non-empty or when `LIB` contains any entry outside the system-drive (`%SystemDrive%`, defaulting to `C:`) immutable MSVC / Windows Kits / Microsoft SDKs / LLVM whitelist after canonical path resolution, while the effective link context key incorporates length-prefixed canonicalized `|winlib:` and any non-empty `LINK`/`_LINK_`/`CL`/`_CL_` values for both `nativebin:` and `testbin:`)
  - `bin/wasm_<sha256>.wasm` (indexed as `wasmbin:<sha256>`)
  - `testbin/<sha256>` (`pionc test` objects and binaries, indexed as `testbin:<file>`, §5.3)
  - `testmeta/<sha256>.tsv` (`pionc test` source-hash metadata fast path mapping `test_src_key` to `NONE` or the test object key `<okey>` + escaped test names, indexed as `testmeta:<sha256>.tsv`, §5.3)
  - `testres/<sha256>` (`pionc test` cached pure-test passes, `pass-v1\n`, indexed as `testres:<sha256>`, §5.3)
  - `lean/<sha256>.lcache` (`pionc extract-lean` cached extracted package files and metadata with trailing SHA-256 integrity digest, indexed as `lean:<sha256>`, §5.5)
  - `pins/<pid>_<seq>.pin` + `.pin.lock` (kernel-locked per-process live CAS pin files; automatically released on crash/SIGKILL and cleaned by subsequent runs)
  - `index.tsv` (`<key>\t<bytes>\t<last_access_ms>`, keys whitelist-validated via `cas_is_safe_key`; bucket removals verify real directories via `lstat`)
- Eviction: during a command (`build`/`test`/`check`), all HIT/MISS CAS keys are pinned both in-memory and in `$PION_CACHE_DIR/pins/`, preventing intra-batch, cross-phase, and cross-process self-eviction;
  eviction while recording only removes unpinned LRU entries.
  After linking, copying outputs, or completing all test child processes, post-run eviction releases the process's own pin, refreshes `last_access_ms` on all keys used by the run, and trims total bytes exceeding `$PION_CACHE_MAX_MB` (default 2048 MB) down to the 80% watermark while never evicting keys pinned by active concurrent `pionc` processes or returned output `keep_keys`.
- **Profiler & bench CAS isolation (§4.3, §5.8, §5.9)**:
  - Native `.ssa` / `.o` keys add `NO_INLINE_RC=1` **only** when `(prof_mask & PION_PROF_RC) != 0` (also forwarded to workspace worker specs). `--profile=cpu` and `--profile=alloc` reuse the regular `--release` `.ssa` / `.o` entries byte-for-byte and only relink against `libpionrt_prof.a`.
  - Linked binary keys (`nativebin:` for `pionc build|run --profile`, `benchbin:` for `pionc bench` runners) include `prof_mask` and the content SHA-256 of the linked `libpionrt_prof.a` (never its size alone). `benchbin:` keys wrap the full `nativebin:` link key (options, toolchain context) and apply the same fail-closed eligibility (plus no locally kept C object);
    an ineligible bench runner is linked privately and never published.
    A bench runner SSA of at least 4 MiB that the `objs-v2` chunk plan cuts into more than one chunk compiles its chunks with up to `--jobs` QBE workers into the runner's private staging directory and links from them;
    these chunk objects never enter the shared CAS (`obj/` or `testbin/`), and `PION_CAS_TRACE=1` prints `[cas] bench=<pkg> chunks=<n> private`.
    The per-unit `syms` sidecar (§5.9) is cached next to its unit.
  - Wasm32 keys (workspace, single-file, and `bench --target wasm32`) include the compiler fingerprint (`wasm_fp`), `wasm_names`, `no_main`/`entry_symbol`, `wasm_flags` (`--wasm-trap-panic` / `--wasm-plugin`), `prof_mask`, and the `wasm-opt` tag.
  - On-demand profile runtime builds live in `$PION_CACHE_DIR/rt/`, keyed by `rt_prof_v4:<target>:<cc_ver>:<sysroot>:<flags>:<sha256 of pion_rt.{c,h}, pion_prof.{c,h} and pion_math.c>`, always compiled with `-DPION_PROF=1 -fno-omit-frame-pointer` (plus `-mno-omit-leaf-frame-pointer` where supported).
  - The default `libpionrt.a` never contains profiler code (0-byte delta), and no profile or bench artefact is ever written into the source worktree.
- **Invariant**: Running `pionc check`, `pionc build`, or `pionc test` MUST leave `git status --ignored` completely clean inside the source worktree (except an explicitly requested `-o <out>` output binary path).

### 6.1 Cross Compilation & Distribution

- **Target specs**: every `--target <spec>` (`build`, `run`, `test`, `check`, `bench`, `doc`, `lint`, `query`, `doctor`) and `PION_TARGET` accept a target name (§6 `[targets]` list), a Linux target with a libc suffix, or a triple alias.
  Suffixes apply to `amd64_sysv`, `arm64` and `rv64`: `-gnu.X.Y[.Z]` pins the oldest glibc the executable runs on (Zig's `gnu.X.Y` form), `-musl` links musl into a **fully static** executable (`-static`, no `PT_INTERP`, no `DT_NEEDED`), and `-gnu` is the plain target.
  Triple aliases map one-to-one: `x86_64-linux-gnu[.X.Y]` = `amd64_sysv[-gnu.X.Y]`, `aarch64-linux-gnu[.X.Y]` = `arm64[-gnu.X.Y]`, `riscv64-linux-gnu[.X.Y]` = `rv64[-gnu.X.Y]`, `x86_64-linux-musl` = `amd64_sysv-musl`, `aarch64-linux-musl` = `arm64-musl`, `riscv64-linux-musl` = `rv64-musl`, `aarch64-macos` = `arm64_apple`, `x86_64-macos` = `amd64_apple`, `x86_64-windows-gnu` = `amd64_win`, `aarch64-windows-gnu` = `arm64_win`. The canonical name of a spec is `<target>[-<libc>]` (`amd64_sysv-gnu.2.28`). The libc part only changes the C side (C compiler/linker target triple, runtime archive, link flags): QBE objects are the same for every libc of a target.
  `pionc` records it for the current process in `PION_TARGET_LIBC` (internal;
  set or cleared on every invocation from `--target` / `PION_TARGET`, never read from the caller).
- **Zero-configuration cross C toolchain**: when the target — from `--target` or `PION_TARGET`, compared with the real host (never with `PION_TARGET` itself) — is a Linux or Windows target that is not the host (or carries a libc suffix), the C side without `CC` (and the C++ side without `CXX`;
  each side follows only its own variable) picks the compiler / link driver in this order: (1) Zig — `$PION_ZIG`, which must exist (a missing one is `E_CROSS_NO_TOOLCHAIN` before compiling, never a fallback), else `zig` on `PATH` — used as `zig cc` / `zig c++` with `-target <triple>` (`x86_64-linux-gnu.2.28`, `aarch64-linux-musl`, `x86_64-windows-gnu`, `aarch64-windows-gnu`, …) and archived with `zig ar --format=gnu rcsD`;
  (2) a distro cross GCC on `PATH` (`x86_64-linux-gnu-gcc`, `aarch64-linux-gnu-gcc`, `riscv64-linux-gnu-gcc`, `x86_64-w64-mingw32-gcc`;
  for `arm64_win` llvm-mingw's `aarch64-w64-mingw32-clang`;
  `…-g++` / `…-clang++` for C++) with its sibling `…-ar`;
  (3) otherwise the build stops before compiling with `E_CROSS_NO_TOOLCHAIN` and a fix (install Zig or the named cross GCC, set `PION_ZIG` or `CC`). A libc suffix needs Zig (`E_CROSS_NO_TOOLCHAIN` without one);
  with an explicit non-Zig `CC`, `-gnu.X.Y` fails with `E_TARGET_LIBC_NEEDS_ZIG` while `-musl` is passed through (`-static`) for a musl-targeting `CC` such as `musl-gcc`. A Windows host building for the other Windows architecture keeps its existing default (`clang` / `gcc`,
  multi-target MinGW toolchains). The driver is resolved afresh in each process (no answer is passed through the environment). Explicit `CC` / `CXX` / `AR` always win and behave as before, Apple,
  iOS and Android targets keep their toolchains, and a native build without a suffix never looks for Zig (the decision is made from the environment and the target name alone). A C driver is an argv prefix rather than a single executable: for `zig` (auto-selected,
  or `CC=zig`) the prefix is `zig cc -target <triple> -fno-sanitize=all -g0 -Wno-unused-command-line-argument` — plain-`cc` defaults instead of Zig's Debug-mode UBSan + DWARF,
  which later `-O*` / `-g` / `-fsanitize=` flags still override — and every Zig link (executables and `--emit-cdylib`) adds `-Os`, which makes Zig build the libc parts it links statically (musl,
  MinGW CRT, compiler-rt) in ReleaseSmall.
  Symbol tables follow native builds where Zig allows it: ReleaseSmall links are stripped unless a `-g` is present, so glibc links (which build no libc) also get `-g` unless `--strip` is given and keep `.symtab` (plus ~6 KB of DWARF from Zig's C runtime startup files) for `diag native-size` and the profiler.
  musl and Windows links stay stripped: with `-g` Zig would also keep the DWARF of the libc it builds for them (~1 MB for musl), its linker has no strip-debug-only mode (`-S` / `--strip-debug` strip everything) and `zig objcopy --strip-debug` is unimplemented for these outputs;
  PE links made by `lld` never carry a COFF symbol table anyway.
  A `CC` / `CXX` (or `PION_ANDROID_CC` / `PION_ANDROID_CXX`) value is used as written when the whole value names an existing executable (a path with spaces);
  otherwise it is split on whitespace (no quote processing) into the executable and its leading arguments — `CC="ccache gcc"`, `CC="gcc -m32"`, `CC="zig cc"` — and those words are the driver's identity in every cache key (`cstub_*`, the cross runtime, the link context, `cache key`'s `cc_abi`);
  for `zig` a `cc` / `c++` word in the value is not repeated and a `-target` in it replaces the automatic triple.
  A value without whitespace never touches the file system.
  A cross or libc-variant build whose `c_sources` file fails to compile stops with `E_CROSS_C_SOURCE` (after the compiler's own output), naming the file and its package;
  a failed link stops with `E_CROSS_LINK`, listing every package that links system libraries for the target and the `[link…]` table each comes from (`` `tls` ([link.linux] libs = ["ssl", "crypto"]) ``): Zig bundles only libc, so anything else must come from the target's sysroot (`--sysroot <dir>`) or a `CC` for the target;
  `pionc doctor --target <spec> <project>` lists them before building.
  Zig's own cache (`$ZIG_GLOBAL_CACHE_DIR`, by default `~/.cache/zig`) keys the libc / compiler-rt it builds for musl, MinGW and glibc links on its inputs' inode numbers, so a copy restored by CI caching (`actions/cache` and similar) — even to the same path with the same modification times — misses and is rebuilt (20–40 s per CI job that links Zig-built libcs);
  caching it in CI saves nothing beyond the download, so cache the Zig distribution only.
- **Archiver** (`--emit-staticlib` and cross runtimes): explicit `AR` wins, followed by the recognized Zig C driver, a sibling `llvm-ar` or `<triple>-ar`, then the Android NDK's `llvm-ar` on Android.
  Before falling back to `ar`, a Darwin host targeting a non-Apple platform tries Zig (`PION_ZIG` or `PATH`) and then `llvm-ar` (on `PATH` or in a Homebrew LLVM installation), even when `CC` is a wrapper.
  Zig uses `ar --format=gnu rcsD` (`--format=darwin` for Apple targets), and `llvm-ar` on Darwin uses `--format=gnu rcsD` for non-Apple targets.
  The driver rejects an archive without a nonempty ordinary member even if the tool succeeds.
  Failure to archive a cross runtime stops before publication or linking with `E_CROSS_RUNTIME_BUILD`.
- **macOS runtime selection**. For `arm64_apple` and `amd64_apple`, the C driver and runtime cache key use the effective deployment target (11.0 minimum on arm64 only).
  The highest macOS minimum among all recognized Mach-O archive members governs compatibility.
  If no compatible prebuilt runtime remains, the driver rebuilds from source into CAS, falling back to scalar code for incompatible optional SIMD archives.
  A link without a usable replacement reports `E_MACOS_MINOS_MISMATCH`.
  An explicit `PION_RT_LIB` above an explicit `MACOSX_DEPLOYMENT_TARGET` fails at link time, except for compiler bootstrap archives (`libpionrt_cli*`).
- **Cross runtime archive**: a cross target — and every libc-variant target, even for the host's own architecture, which never links the host's `libpionrt.a` / `libpionrt_simd.a` or `PION_RT_LIB` — links a `libpionrt.a` built on demand from `pion_rt.c` and `pion_math.c` with the target's C driver and cached in CAS as `obj/pion_rt_<target>_<sha256>.a`. Its C flags come from one table shared with `scripts/build-runtime.sh` (`drv_rt_target_cflags`;
  `sh scripts/build-runtime.sh --print-flags --target <t>` prints the script's side and `tests/e2e/cross_toolchain` diffs the two): the canonical flags of the target's `build-runtime.sh` case (`-Os -mbranch-protection=none -fno-stack-protector …` on Linux ARM64, `-O2 … -fno-ident` on Linux x86_64 / RISC-V and Windows x64, `-Os` on Windows ARM64 and macOS, where `-Xclang -fno-split-cold-code` is probed next;
  every ELF case ends with `-ffunction-sections -fdata-sections` and every COFF case with `-ffunction-sections` (a section per COFF datum costs a header and a long name each), one section per runtime function, so a program links only the runtime functions it reaches, while Mach-O dead-strips per symbol;
  the deployment-target flag is a target flag, not a runtime flag), then `-ffp-contract=off`, then each of the case's probe flags the driver accepts with `-Werror` (`-mtls-dialect=gnu2`,
  `-fcf-protection=none`, `-fno-addrsig`, …), then `PION_RT_EXTRA_CFLAGS` (whitespace-split, so custom allocator hooks such as `-DPION_RT_ALLOC_HEADER=…` reach cross runtimes too). iOS and Android keep `-std=c11 -O2 -ffp-contract=off -fPIC -fno-asynchronous-unwind-tables`.
  The `pion-rt-cross-v6` key hashes the archiver identity and invocation mode, target, C driver argv prefix and toolchain identity (§6), target C flags, canonical flags, probe flags (including early probes), `PION_RT_EXTRA_CFLAGS` and the hashes of `pion_rt.c`, `pion_rt.h` and `pion_math.c` (archived as members `pion_rt.o` and `pion_math.o`, built with the same flags).
  The archiver identity includes its resolved and canonical paths.
  Native Zig, GNU and LLVM archiver modes use the version fingerprint (`zig version` or `--version`, falling back to size and mtime).
  Native Apple archivers and unrecognized native tools on Darwin use size and mtime directly because Apple `ar` prints usage on `--version`.
  For a wrapper script the identity includes its SHA-256 instead of running a version probe.
  Restoring the same tool at the same path with its mtime preserved can invalidate the local probe cache without changing the runtime key.
  Before reuse, the membership check reads only archive and member headers with short name prefixes, skipping indexes and name tables to find a nonempty member.
  An empty or index-only runtime archive counts as a miss and is rebuilt.
  The same driver identity (argv prefix) keys `c_sources` objects (`cstub_*`) and the native link context (`|drv:` of `linkctx`, whose `eff:` also lists the Zig `-Os` and musl `-static` flags), so each libc variant has its own C objects and executables while identical requests hit.
  `libpionrt_simd.a` is not built for cross or libc-variant targets: their SIMD primitives use the scalar QBE SSA fallback (same results, no vector kernels).
- **Floating point across libcs**: IEEE-754 arithmetic, `sqrt`, rounding / conversions, `Double`/`Float` formatting and the runtime's own math (built with `-ffp-contract=off` on every target) are bit-for-bit identical between a native build and any cross / libc-variant build of the same program.
  Transcendental functions (`exp`, `ln`/`log*`, `pow`, `cbrt`, trigonometric and hyperbolic functions) call the target's C `libm` and may differ in the last ulp or in a NaN's sign between libcs: musl has its own `libm`, and a glibc floor below 2.29 binds the pre-2.29 symbol versions of `exp`/`log`/`pow` and the SVID-wrapper versions of functions such as `asin`/`acos`/`log` (domain errors). A floor equal to the runtime glibc gives byte-identical results;
  code that needs bit-exact transcendental results on every target uses a pure-Pion math package (`dmath`).
- **Build output files**: `pionc build` accepts `--output` as an alias for `-o`.
  Before compilation, each build rejects an existing directory at its executable, Wasm module or explicit `--emit-ssa`, `--emit-asm`, `--emit-obj`, `--emit-staticlib` or `--emit-cdylib` file path.
  In target-list mode this check applies to each target's output file, leaving the stem and `--out-dir` free to name directories.
- **`pionc build --target a,b,... [--out-dir <dir>] [-o <dir/stem>] [--json] [--jobs <n>] …`** (or repeated `--target`): builds every listed spec (validated up front: `E_TARGET_UNKNOWN`, `E_BUILD_TARGET_DUPLICATE`) as a child `pionc build --target <spec> -o <dir>/<stem>-<spec>[.exe]` with all other options passed through, running at most `--jobs` children at once (each with `--jobs` divided among them). `<dir>` is `--out-dir`, else `-o`'s directory, else `.`;
  `<stem>` is `-o`'s base name, else the root package name, else the input file / directory name.
  Every target is attempted;
  the exit status is `1` if any failed.
  Text output prints `ok    <spec>  <path>  <bytes> B` / `FAIL  <spec>  (exit code <n>)` (each child's own diagnostics go to stderr);
  `--json` prints `{"ok":bool,"targets":[{"target","ok","path","bytes","exit_code","output"}]}` in the listed order.
  `--emit-*` and `--diag-compile` name a single file and are rejected with several targets (`E_INVALID_ARGS`);
  an `--out-dir` that cannot be created fails before any build (`E_BUILD_OUT_DIR`);
  an empty spec (`--target ""`, `a,,b`) is `E_TARGET_UNKNOWN`, never the host.
  `--json` or `--out-dir` make even one target (or, without `--target`, the current target) such a list of one;
  without them a one-target build is unchanged.
  On POSIX hosts each child's stdout and stderr are captured per target (through `/bin/sh`), so `--json` stdout is exactly one JSON line and parallel targets' diagnostics never interleave: after the builds each target with output gets a `--- <spec> (exit code <n>) ---` block on stderr, and its text is the target's `"output"` field;
  on Windows hosts children inherit the streams (`"output"` is empty).
- **`pionc diag deps <bin> [--allow <lib>[,<lib>...]]... [--allow-system] [--max-glibc X.Y[.Z]] [--max-macos X.Y[.Z]] [--static] [--json]`**: lists an executable's dynamic dependencies, parsed in pure Pion (no `readelf` / `otool` / `objdump`): ELF64 `PT_INTERP`, `DT_NEEDED` (in order, with the filtees of `DT_AUXILIARY` / `DT_FILTER`, which the loader loads too) and every `GLIBC_*` version of `.gnu.version_r` (`DT_VERNEED` chains);
  Mach-O 64-bit `LC_LOAD_DYLIB` / `LC_LOAD_WEAK_DYLIB` / `LC_REEXPORT_DYLIB` / `LC_LAZY_LOAD_DYLIB` / `LC_LOAD_UPWARD_DYLIB`;
  PE32 / PE32+ import and delay-import DLLs (deduplicated, machine `x86_64` / `arm64`). Fat Mach-O is rejected.
  Input is untrusted.
  Only the shape a linker produces is accepted: the structure is checked first, and any deviation is `E_DIAG_DEPS_FORMAT`, never a partial answer a gate could pass on (a read past the end of the file is caught by a sticky bounds flag as well):

  | Format | Structural checks |
  |---|---|
  | ELF64 | little-endian ELF64, `EI_VERSION` 1; `e_phentsize` 56 and the program header table in the file (`PN_XNUM` rejected); `PT_LOAD` / `PT_INTERP` / `PT_DYNAMIC` bytes in the file; **at most one `PT_INTERP`**, naming a non-empty path terminated inside it; **at most one `PT_DYNAMIC`**, a whole number of 16-byte entries ending in `DT_NULL`; single-valued `.dynamic` tags (`DT_HASH`, `DT_STRTAB`, `DT_SYMTAB`, `DT_STRSZ`, `DT_SONAME`, `DT_GNU_HASH`, `DT_VERSYM`, `DT_VERNEED`, `DT_VERNEEDNUM`) at most once; with any `DT_NEEDED` or `DT_VERNEED`, both `DT_STRTAB` and `DT_STRSZ` present, `DT_STRSZ` without its top bit and inside the `PT_LOAD` segment of `DT_STRTAB`; every `DT_NEEDED` name non-empty and inside `[DT_STRTAB, DT_STRTAB + DT_STRSZ)`; `DT_VERNEED` and `DT_VERNEEDNUM` together or not at all, `1 <= DT_VERNEEDNUM <= 4096`; exactly `DT_VERNEEDNUM` `Elf64_Verneed` records (`vn_version` 1, `vn_cnt >= 1`), the last one's `vn_next` 0 and every other one's non-zero, each with exactly `vn_cnt` `Elf64_Vernaux` entries linked the same way through `vna_next`, at most 65536 entries in all, every record and name inside its segment / the string table; when section headers exist (`e_shentsize` 64, in the file; `e_shnum` 0 with `e_shoff` set rejected), at most one `SHT_DYNAMIC`, exactly `PT_DYNAMIC`'s bytes, and at most one `SHT_GNU_verneed`, starting at `DT_VERNEED` with `sh_info == DT_VERNEEDNUM`, neither without its dynamic counterpart |
  | Mach-O 64 | `sizeofcmds` in the file, `ncmds <= sizeofcmds / 8`; every load command at least 8 bytes, a multiple of 8, inside `sizeofcmds`; dylib commands at least `dylib_command` (24 bytes), name offset inside the command, a non-empty name terminated inside it; fat files rejected |
  | PE32 / PE32+ | `e_lfanew` and the `PE\0\0` signature in the file; optional header and section table (at most 96 sections) in the file; every section's raw bytes in the file; magic `0x10b` / `0x20b` with room for its data directories; a declared import / delay-import directory entry inside the optional header; an `.idata` section only with a declared, non-zero import directory; import directories and every descriptor (at most 4096) inside one section's raw bytes, ending in a null descriptor; DLL names non-empty and terminated inside their section |

  `tests/e2e/diag_deps/diff_readelf.py` checks this against `readelf`: on structural mutations of real executables (each program header's type / size / copy over another, each `.dynamic` entry's tag / value / copy, each `.gnu.version_r` count / version / link / name, an empty interpreter), `pionc` either reports `E_DIAG_DEPS_FORMAT` or lists every dependency, interpreter and `GLIBC_*` version `readelf -lWdV` shows.
  `tests/e2e/diag_deps/diff_objdump_pe.py` does the same for PE32+ against GNU `objdump -p` (section headers, data directories, import descriptors, `NumberOfSections`, `SizeOfOptionalHeader`, `NumberOfRvaAndSizes`). Gates (each violation makes the exit status `1`): `--allow` (repeatable, comma lists, `*` / `?` globs, matched against the full name or its base name, case-insensitive for PE) and `--allow-system` restrict `needed`. `--allow-system` matches the **whole** dependency string against its format's table, never a base name:

  | Format | `--allow-system` accepts | Never system |
  |---|---|---|
  | ELF64 (`DT_NEEDED`) | `libc.so.6`, `libm.so.6`, `libpthread.so.0`, `libdl.so.2`, `librt.so.1`, `libutil.so.1`, the glibc loaders (`ld-linux-x86-64.so.2`, `ld-linux-aarch64.so.1`, `ld-linux-riscv64-lp64d.so.1`), musl's `libc.musl-*.so.1` / `ld-musl-*.so.1` | any name with `/` or `\` (`/tmp/evil/libc.so.6`) |
  | Mach-O (install names) | `/usr/lib/libSystem.B.dylib`, `/usr/lib/libc++.1.dylib`, `/usr/lib/libobjc.A.dylib`, `/System/Library/Frameworks/*` | `@rpath/…`, `@loader_path/…` and other relative names, any path with `/./` or `/../` |
  | PE (DLL names, case-insensitive) | `kernel32.dll`, `ntdll.dll`, `kernelbase.dll`, `ws2_32.dll`, `ucrtbase.dll`, `msvcrt.dll`, `api-ms-win-*.dll` and the other Windows system DLLs of `dd_system_allow` | any name with `/` or `\` |

  ;
  `--max-glibc` fails when the highest `GLIBC_x.y[.z]` requirement (`GLIBC_PRIVATE` ignored) is newer (an ELF without `GLIBC_*` requirements — static, musl, no `.gnu.version_r` — passes: it needs no particular glibc);
  `--max-macos` fails when the minimum macOS version the binary declares (the `macos` `LC_BUILD_VERSION` minos, or `LC_VERSION_MIN_MACOSX`) is newer, or when it declares none (no version command, or only iOS / Mac Catalyst / other platforms' ones: `macos_too_new` with subject `minos unknown`).
  A gate never passes a field it cannot read: an unreadable file is `E_DIAG_DEPS_FORMAT` under every gate, and `--max-glibc` on a Mach-O / PE or `--max-macos` on an ELF / PE (formats that do not record the field) is a `not_applicable` violation whose subject is the option;
  `--allow` / `--allow-system` read `needed`, which every accepted file records (an ELF without `PT_DYNAMIC`, a Mach-O without dylib commands, a PE without import directories have none: they pass);
  `--static` fails unless the file is a fully static ELF executable (no `PT_INTERP`, no `DT_NEEDED`;
  a shared object is never static). `kind` is `exe` (fixed address: ELF `ET_EXEC`, Mach-O `MH_EXECUTE` without `MH_PIE`, PE without `DYNAMIC_BASE`), `pie` (ELF `ET_DYN` with an interpreter or `DF_1_PIE` — a static PIE —, Mach-O with `MH_PIE`, PE with `DYNAMIC_BASE`) or `shared` (ELF `ET_DYN` otherwise, Mach-O dylib / bundle, PE with `IMAGE_FILE_DLL`);
  other ELF types / Mach-O file types are `E_DIAG_DEPS_FORMAT`. `glibc_versions` is sorted by version (non-numeric names such as `GLIBC_PRIVATE` last). `min_os` / `platform` report the minimum OS version: Mach-O `LC_BUILD_VERSION` (`platform` `macos` / `ios` / `ios-simulator` / `maccatalyst` / `tvos` / `watchos` / `visionos`;
  one per platform — a zippered binary has a `macos` and a `maccatalyst` one, both listed in `platforms`, `min_os` / `platform` the macOS one — or a single `LC_VERSION_MIN_*`, never both kinds;
  else `E_DIAG_DEPS_FORMAT`);
  PE the subsystem version (`MajorSubsystemVersion.MinorSubsystemVersion`, the oldest Windows the loader accepts) with `platform` the subsystem (`console`, `gui`, …) — reported, not gated;
  ELF `null`. `--json`: `{"ok":bool[,"code":"E_DIAG_DEPS_GATE"],"file","format":"elf64|macho64|pe32+|pe32","machine","kind":"exe|pie|shared","static":bool,"interp":str|null,"needed":[...],"glibc_max":str|null,"glibc_versions":[...],"min_os":str|null,"platform":str|null,"platforms":[{"platform","min_os"}],"violations":[{"kind":"not_allowed|glibc_too_new|macos_too_new|not_static|not_applicable","subject","detail"}]}` (`platforms`: Mach-O version commands, `[]` for ELF / PE);
  text output lists the same and prints one `error[E_DIAG_DEPS_GATE]: <kind>: <subject> (<detail>)` line per violation on stderr.
  Unreadable / malformed input is `E_DIAG_DEPS_FORMAT`, bad arguments `E_DIAG_DEPS_USAGE`.
- **Size budget (`pionc diag native-size --max-bytes <N>`)**: a post-link gate on the executable's file size.
  Over budget, the exit status is `1`, text output adds `error[E_DIAG_SIZE_BUDGET]: <bin> is <n> bytes, over --max-bytes <N>` on stderr and `--json` starts `{"ok":false,"code":"E_DIAG_SIZE_BUDGET","max_bytes":N,...}` (within budget `{"ok":true,"max_bytes":N,...}`), followed by the usual report.
  The gate needs no symbols: for an executable the report cannot analyse (stripped, a Zig musl link) it still applies and `--json` is `{"ok":bool[,"code"],"total_bytes","max_bytes","analysis":"unavailable","analysis_error"}` — but only for a file that passes `diag deps`' structural checks (§6.1) as an ELF64, Mach-O 64-bit or PE executable;
  anything else (a text file, a malformed binary) is an error, and so is `--diff` when either side cannot be analysed or the `--diff` file cannot be read.
  Every `native-size` report carries `"analysis":"full"`, or `"partial"` when the symbols cover less than 90% of the executable code (a Mach-O whose local symbols are stripped — the default `ld64 -x` link keeps only exported names —, a stripped ELF section, …: the attribution is then a lower bound);
a PE without a COFF symbol table (a Zig / `lld-link` Windows link, or `--strip`) gets a sections-only `partial` report, which `--max-bytes` gates like any other.
Every failure has a stable `code`: `E_DIAG_NATIVE_USAGE` (arguments), `E_DIAG_NATIVE_FORMAT` (not an executable the structural checks of `diag deps` accept, or unreadable), `E_DIAG_NATIVE_NO_SYMBOLS` (a readable ELF / Mach-O executable without the symbols analysis needs: stripped). A `partial` report carries a `reason`.
- **`pionc install [<path>|<git-url>|<name>] [--path <p>|--git <url>] [--tag <t>|--rev <r>|--branch <b>] [--subdir <s>] [--registry <url_or_path>] [--root <prefix>] [--bin <name>] [--locked] [--offline] [--json]`**: builds the release executable of a package and installs it as `<prefix>/bin/<name>[.exe]`. Source — decided in one place (`drv_install_classify`): at most one of the positional argument, `--path` and `--git` (two is `E_INSTALL_USAGE`);
  none means `--path .`. A positional argument is a path when written as one (`/…`, `./…`, `../…`, `~/…`, `C:\…` / `C:/…`, any `\`;
  existing or not — a missing one is `E_INSTALL_SOURCE` "no such path", never a registry lookup) or when it exists;
  else a git URL when it has a scheme (`https://`, `ssh://`, `file://`), the scp-like `user@host:path` form (any user) or a `.git` suffix;
  else a registry package name (letters, digits, `_`, `-`) resolved like `pionc add` (registry choice §6, `--registry`);
  anything else is `E_INSTALL_USAGE`. `--tag` / `--rev` / `--branch` / `--subdir` need a git source and `--registry` a registry name (`E_INSTALL_USAGE` otherwise). Git and registry sources resolve through the shared git cache like a git dependency (§6). When the source is resolved again:

  | Source ref | Online (with or without `--locked`) | `--offline` |
  |---|---|---|
  | `--branch b` / none (default branch) | the remote's current commit every time: new commits are installed, the same commit is `changed: false` | the commit the last install recorded |
  | `--tag t` | the tag's commit. A tag is treated as immutable, as for git dependencies: when the remote moves it to another commit, a reinstall still installs the commit first resolved (to switch, use `--rev` or another tag); a reinstall resolves the tag from the git cache when it already holds it (`$PION_GIT_CACHE_DIR`, shared by every project and install: no network query, so a move goes unnoticed);
only when the tag is fetched from the remote again (not in that cache, e.g. a fresh `$PION_GIT_CACHE_DIR`) and resolves to a different commit than the install lock recorded, it prints `warning: tag `t` of <url> now points to <new>, not to <old> …` and installs the recorded commit | the commit the last install recorded |
  | `--rev r` | exactly `r` | exactly `r` |

  The recorded commit lives in a per-source install lock under `$PION_CACHE_DIR/install/` that only `--offline` reads (no network;
  the registry index is then read from its existing mirror);
  `--locked` never affects this table.
  the checkout's regular files and directories are copied to a private `$PION_CACHE_DIR/install/src-<hash>` (removed afterwards, on failure too;
  symbolic links are skipped, never followed, and names that collide on the destination file system are an error) so the shared checkout is never written, even when the build records a `pion.lock`;
  the package's lock is the one `pionc build` uses for it (`drv_lock_path_for`: the workspace root's `pion.lock` for a workspace member — taken from the commit when a sparse checkout left it out — else the package's own);
  for a package that ships none, the one its last successful install resolved is kept beside the copy (`src-<hash>.pion.lock`) and put back there before the next build, so reinstalls and `--offline` pick the same dependency revs.
  Options take `--opt value` or `--opt=value`;
  an option is given or not — an explicit empty value (`--git ""`, `--path=`, an empty positional argument) and a repeated option are `E_INSTALL_USAGE`, never "not given";
  `--help` / `-h` prints the usage (`{"ok":true,"usage":...}` with `--json`). The build is `pionc build --release --target <host> [--locked] [--offline] -o <stage>` (always the host, whatever `PION_TARGET` says): `--locked` / `--offline` mean what they mean for `build` — `--locked` (like `cargo install --locked`) only requires the package's own committed `pion.lock` to be current and never applies to looking up the install source itself (a cold cache with a committed lock installs);
  `--offline` fetches nothing, so a source not installed before fails with `E_INSTALL_SOURCE`. `<prefix>` is `--root`, else `$PION_INSTALL_ROOT`, else `$HOME/.pion` (`%USERPROFILE%\.pion`), the prefix `scripts/install.sh` installs the toolchain into;
  `<name>` is `--bin` or the package name.
  The executable is staged under its final name in an exclusively created private directory inside `<prefix>/bin` and renamed over the destination only when its bytes differ, so reinstalling an unchanged source is a no-op (`changed: false`;
  the macOS CAS copy keeps the linked ad-hoc signature). Output: `installed|unchanged <pkg> <version> (<source> <location>[ @ <rev12>]) -> <path>`, or with `--json` `{"ok":true,"action":"install","package","version","source":"path|git|registry","location","rev","path","bytes","changed":bool}`. Errors: `E_INSTALL_USAGE`, `E_INSTALL_SOURCE`, `E_INSTALL_BUILD` (after the build's own diagnostics), `E_INSTALL_WRITE`, and the registry codes of §6 (`E_REGISTRY_DISABLED`).
- **`pionc build --strip`**: links executables and `--emit-cdylib` libraries (whose dynamic symbol table stays) without the symbol table and debug info: `-s` for ELF / PE (PE links made by `lld` — Zig, llvm-mingw — carry no COFF symbol table to begin with, so there `--strip` does not change the output);
  for Mach-O, whose `ld64` has no full strip, `-x -S` (local symbols — every Pion-internal function — and debug info;
  exported symbols stay). The flags are part of the link context key (`eff:` / `|strip:` on the direct `ld64` path). With `--profile` it fails with `E_PROFILE_STRIPPED`. Internally the switch travels as `PION_LINK_STRIP=1`, cleared on every invocation.

---

## 7. Standard Library (`std/`)

Plain Pion packages that ship with the toolchain and are imported through `pion.toml` as `<name> = { std = true }` (§6;
inside this repository `path` dependencies work too);
each has `*_test.pion` tests and is `pionc fmt --check` clean.

- **`std/json`**: JSON values, parser and serializer, and the streaming API `#derive(Json)` targets (§3.2 **Derives**).
  - **Entry points**:

    | | write into a `StringBuilder` | to a `String` | from a `String` | read from a `Reader` |
    |---|---|---|---|---|
    | `T : WriteJson` / `FromJson` (primitives, `JsonValue`, non-generic derived types) | `write(sb, v)` | `to_string(v)` | `from_str(text)` | `T::read_json(r)` |
    | `Array[T]` | `write_array(sb, xs)` | `array_to_string(xs)` | `array_from_str(text)` | `read_array(r)` |
    | `Map[String, V]` (keys written in byte order; a repeated key is a decode error) | `write_map(sb, m)` | `map_to_string(m)` | `map_from_str(text)` | `read_map(r)` |
    | `Option[T]` | `write_option(sb, o)` | — | — | `read_option(r)` |
    | generic derived `G[...]` (no trait impl yet) | `v.write_json(sb)` | `v.to_json_string()` | `G::from_json_str(text)` | `G::read_json(r)` |
    | tree (legacy) `ToJson` / `JsonValue` | — | `encode(v)`, `stringify(v)` | `parse(text)` (`Result[JsonValue, String]`) | `JsonValue::read_json(r)` |

    `ToJson` / `encode` are the earlier tree interface, kept with the same signatures: they build a `JsonValue` first;
    `WriteJson` writes straight into the builder (no tree, no per-node allocation). `JsonValue` implements both `WriteJson` and `FromJson`, so a field can hold arbitrary JSON.
    `reader(text)` / `reader_with_depth(text, n)` / `finish(r, res)` build a decode by hand;
    `Reader` has `begin_object`, `next_key`, `key_is`, `key`, `begin_array`, `next_element`, `end_array(n)`, `peek`, `peek_string`, `string_is`, `peek_object_tag(key)`, `take_null`, `expect_null`, `skip_value`, `read_string`, `read_bool`, `read_double`, `read_int_in(min, max, name)`, `read_uint64` and the error builders `type_error`, `duplicate_key`, `missing_key`, `unknown_variant`, `unknown_variant_named`, `expected_variant`, `extra_variant_key`, `short_array`;
    `peek()` returns the `ValueKind` (`Null`, `Bool`, `Number`, `String`, `Array`, `Object`) of the next value from its first byte after whitespace without consuming it (the reader stays on that byte, so calling it again returns the same, and the value itself is checked only by the read that follows), and a `Syntax` error at the end of the input (`unexpected end of input`) or at a byte no value starts with (`unexpected <found>`).
    `at_key` / `at_index` (generic) and `key_error` / `index_error` put a path segment in front of an error.
    Tagged enums (§3.2 **Derives**, container attribute): `peek_object_tag(key)` reads the string value of `key` in the object that comes next, wherever it is, validating the whole object, and leaves the reader back at its `{` (errors: not an object `Type`, the key twice `Duplicate`, a non-string value `Type` at `.key`, no such key `Missing`);
    the derived decoder then reads the object again for the payload (internally tagged: the payload's decoder, which skips the tag as an unknown key, or for a `Map[String, V]` payload a loop that leaves it out;
    adjacently tagged: the `content` key, in any order with the tag and other keys, `Missing` when absent, `Duplicate` when repeated, and for a payload-less variant `null` or no `content` at all).
    `write_tagged_object(sb, head, body)` writes `body`, a JSON object (surrounding whitespace allowed), with `head` (`{"<tag>":"<key>"`, already escaped) put in front of its first key, and panics when `body` is not an object.
  - **Errors**: `DecodeError { kind : DecodeErrorKind, reason : String, offset : Int }` with `path()` (jq style: `$`, `$.items[3].name`, `$["a b"]`) and `to_string()` = `<path>: <reason> (byte <offset>)`;
    `DecodeErrorKind` is `Syntax`, `Type`, `Missing`, `Duplicate`, `UnknownVariant`, `Range`, `Depth`, `Utf8` (append-only). The path is assembled only on the error path.
  - **Decoding rules** (and how serde_json / Go `encoding/json` differ):

    | input | std/json | serde_json | Go |
    |---|---|---|---|
    | missing non-`Option` field without `default` | `Missing` | error | zero value |
    | missing `Option` field, or `null` for it | `None` | `None` | zero value |
    | `null` for a non-`Option` field | `Type` | error | left unchanged |
    | unknown object key | skipped (still validated) | skipped | skipped |
    | repeated key in a struct | `Duplicate` | error | last wins |
    | repeated key in a `Map[String, V]` | `Duplicate` | last wins | last wins |
    | fraction / exponent for an integer (`1.5`, `1e2`, `1.0`) | `Type` | error | error |
    | integer out of range (`Int`, `Int64`, `UInt64`, `Byte`, ...) | `Range` | error | error |
    | `Double` overflow (`1e400`) / underflow (`1e-400`) | `Range` / `0.0` | error / `0.0` | error / `0` |
    | malformed UTF-8 or an unpaired `\u` surrogate in a string | `Utf8` | error | U+FFFD |
    | nesting | at most 128 arrays/objects (`Depth`) | at most 127 | 10000 |
    | trailing characters, trailing commas, comments, leading zeros, `+1` | `Syntax` (`Type` for `+1`) | error | error |

    Numbers are scanned once by one scanner for both `parse` and `Reader`;
    integers in range are read by the scanner itself (no allocation);
    any other number is first rewritten, without changing its value, as `-?0.<digits>e<p>` — the significant digits exactly as written from the first to the last non-zero one (no rounding), leading and trailing zeros folded into the decimal exponent `p`, which saturates and is clamped to ±400 (beyond that the value is 0 or ±Infinity whatever the digits), all-zero input keeping its sign — so every platform's parser sees the plainest form;
    that text goes to the builtin `String::to_double` (correctly rounded: the C library's `strtod` on native targets, the host's `Number` on Wasm32), and a non-finite result is `Range`.
    Scanning is linear in the input (a 100,000-digit number is scanned once).
    Behaviour change: the old `parse` misrounded long decimals and large exponents (wrong bits for 223,772 of 280,273 random decimal strings);
    it now agrees with `strtod`.
  - **Encoding rules**: compact output;
    struct fields in declaration order;
    `Map[String, V]` keys in byte order (`Map` iteration order is a hash order);
    strings escape `"`, `\`, `\b \f \n \r \t` and other control characters as `\u00XX`, keep all other UTF-8, and write each byte that is not well-formed UTF-8 as U+FFFD;
    `Double` is written as `Double::to_string` prints it (the first of `%.15g`, `%.16g`, `%.17g` that reads back to the same bits), plus `.0` when that text has neither a `.` nor an exponent — `1.0`, `0.1`, `1e+16`, `1e-07`, `-0.0` — and NaN / ±Infinity become `null`, exactly as the `stringify` of earlier versions.
    Every finite `Double` round-trips.
    The text is byte-identical to serde_json for 7,663 of the 7,785 normal values of the corpus `std/json/e2e/oracle/serde.floats.txt` (98.43%: every normal power of two, the doubles around each power of ten, range and integer boundaries, seeded random bit patterns);
    the rest differ in three ways: 46 powers of two get one digit more than the shortest (`7.1202363472230444e-307`), exponents are padded to two digits (`1e-07`, serde `1e-7`), and the switch between decimal and exponent form is at other points (`1e-05` / `1e+15`, serde `0.00001` / `1000000000000000.0`).
    Subnormals keep the 15–17 digits of `%g` (`4.94065645841247e-324`), which round-trip but are not always the shortest.
    `stringify` and `JsonValue` use the same string and number layout (behaviour change: invalid UTF-8 bytes in strings are replaced), and `parse` rejects malformed UTF-8 and reads integers up to `Int64` range as `JInt` (behaviour change: 19-digit integers used to become `JFloat`).
    Apart from floats, the output is byte-identical to serde_json, and to Go (`SetEscapeHTML(false)`) where each declares the same shape: `std/json/e2e/oracle/README.md`.
- **`std/fmt`**: `trait Show { show(self : Self, sb : StringBuilder) -> Unit }` (debug rendering, the one `#derive(Show)` generates;
  shape in §3.2) with impls for the integer types, `Byte`, `Float`, `Double`, `Bool`, `Char` and `String`;
  `show(v) -> String`, `write(sb, v)`, `show_array(xs)`, `write_array`, `write_option`, `write_map`, `sorted_keys`, `write_string_lit`.
- **`std/http`**: HTTP/1.1 over `World` TCP — `parse_request`/`parse_response` (with `Transfer-Encoding: chunked` bodies via `decode_chunked`, rejecting stray CR in chunk-size lines), `parse_query` (`a=1&b=x%20y` → `Map[String, String]`, percent and `+` decoding), framing helpers `request_len`/`response_len`, transport-agnostic O(N) incremental framer `HttpFramer` (`http_framer_new`, `http_framer_feed -> HttpFrameStep` (`NeedMore` / `Complete(raw, tail)` / `Error(String)`), `http_framer_finish_eof -> HttpEof` (`Empty` / `Complete(raw)` / `Truncated(raw)`), all `#derive(Eq)`, shared by `std/http` and `std/tls`;
  strips leading blank lines on requests, rejects `Content-Length > MAX_MESSAGE_BYTES` and malformed chunked framing immediately without waiting for body bytes or EOF), `read_http_request`/`read_http_response`, keep-alive (`should_keep_alive`, where HTTP/1.0 defaults to close;
  `format_response_ka`/`format_request_ka`/`write_http_response_ka`) and cursor-buffered `HttpConn` (`new_conn`, `conn_buffered`, `conn_read_request`, `conn_read_response`), which keeps pipelined bytes between requests in O(1) amortized space (preserving pre-existing buffered bytes on `Err`;
  callers should close `HttpConn` after framing/parse errors). Existing `Connection: close` APIs are unchanged.
  For clients that stream bodies of any size (`std/fetch`): `parse_response_head(head) -> Result[ResponseHead, String]` parses a response head without its final blank line strictly — `HTTP/1.1` or `HTTP/1.0`, a 3-digit status `>= 100`, optional reason phrase, `token ":" value` header lines (no whitespace before the colon, no obsolete line folding;
  no byte 0x00–0x1F other than HTAB and no 0x7F in a value or in the reason phrase, RFC 9110 §5.5;
  bytes 0x80 and up pass, as obs-text;
  its own error messages for a malformed status line, status code, header line or header name repeat none of the peer's bytes, while `std/fetch` messages that quote a header value — `Content-Encoding`, `Content-Length`, `Location`, a proxy's reason phrase — still carry it) — into `ResponseHead { version, status, status_text, names : Array[String], values : Array[String] }` keeping wire order, original name case and every repeated field (values have surrounding SP/HTAB removed);
  `is_token(s)` is the RFC 9110 `token` test;
  `ChunkedDecoder` (`chunked_decoder_new()`, `chunked_decoder_feed(d, s, from, out : StringBuilder) -> (status, consumed)`, `consumed` counted per call) runs the same chunked state machine as `HttpFramer` / `decode_chunked` incrementally without the `MAX_MESSAGE_BYTES` cap on chunk data (each chunk-size line with its extensions and the trailer section are capped at `CHUNK_META_MAX` = 64 KiB), appending chunk data to `out` and returning `1` once the last chunk and trailer section are complete (bytes past `from + consumed` are not body), `0` when it needs more input and a sticky `-1` on malformed framing.
- **`std/net`**: non-blocking event-loop poller (`Poller`, `EV_READ`/`EV_WRITE`/`EV_ERR`) over `kqueue` (macOS) / `epoll` (Linux) with `SO_REUSEPORT` multi-worker accept helpers;
  `poller_close` is idempotent (`poller_is_closed`), and post-close `poller_add`/`poller_mod`/`poller_del`/`poller_wait`/`poller_wait_result` fail closed.
  `WriteQueue` (`write_queue_new`, `wq_push`, `wq_push_bytes`, `wq_push_imm_bytes`, `wq_pending`, `wq_is_empty`, `wq_clear`, `wq_advance`, `wq_flush`, `wq_send`, `wq_send_result`, `wq_send_sb`, `wq_send_sb_result`) is a NUL-safe FIFO of segments supporting `String`, `Bytes`, and `ImmBytes`: `wq_push` never copies already-queued bytes (a push into an empty queue or of `>= 4096 B` is queued as-is without a copy;
  smaller pushes behind queued bytes are coalesced into a builder — together with a lone unsent small segment ahead of them, so back-to-back small pushes leave in one write — sealed at 64 KiB or when it is next to send;
  `wq_flush_result` writes a pending tail directly via `tcp_write_sb_nb` without sealing when it drains in one call, and `wq_send`/`wq_send_sb` fast-path an empty queue directly via `tcp_write_nb`/`tcp_write_sb_nb` before queueing any unsent tail), `wq_pending` is `O(1)`, `wq_advance` releases sent segments immediately and compacts the slot array into a right-sized one once its sent prefix is `>= 32` slots and at least half of it (a fully drained queue keeps at most 64 slots), so a queue under sustained backpressure stays linear.
  Enum wrappers replace the `IO_AGAIN`/`0`/`-1` codes for exhaustive `match`: `poller_wait_result -> WaitResult` (`Ready(Int)` / `Timeout` / `Error`), `tcp_read_nb_result`/`tcp_write_nb_result`/`tcp_write_sb_nb_result`/`tcp_write_bytes_nb_result`/`tcp_write_imm_bytes_nb_result -> IoResult` (`Bytes(Int)` / `WouldBlock` / `Eof` (reads only) / `Error`;
  `max_bytes <= 0` is `Error`), `wq_flush_result -> FlushResult` (`Flushed` / `WouldBlock` / `Error`) and `tcp_accept_nb_result -> AcceptResult` (`Accepted(Int)` / `WouldBlock` / `Error`), all `#derive(Eq)` (`Error`, not `Err`, so the variants never shadow `Result::Err`). Cross-thread wakeups: `waker_new(w) -> Result[WakeHandle, String]` opens a `Send` handle not yet bound to a poller (to hand to worker threads, e.g. in an `ImmArray[WakeHandle]`), `poller_attach_waker(w, p, h) -> Bool` registers it with `EV_READ`, `poller_waker_new(w, p)` does both, `waker_wake`/`waker_drain`/`waker_fd` signal and consume it, and `waker_close(w, p, h)` / `waker_close_unattached(w, h)` close it (idempotent, one shared closed flag).
- **`std/udp`**: IPv4 and IPv6 datagrams, multicast, broadcast and local interface addresses.
  The package supports macOS, iOS, Linux, Android and Windows.
  Its link tables compile `std/udp/csrc/` on demand, with `libpionrt.a` `+0 B` and no native sources in `std/net`.
  `UdpSocket::bind(w, addr, port)` takes a numeric IPv4 or unbracketed IPv6 address with an optional numeric scope ID, and port 0 selects an ephemeral port.
  An IPv6 wildcard socket accepts both families, and IPv4 peers use IPv4 text even when the kernel reports a mapped IPv6 address.
  `bind_reuse(w, addr, port, reuse_addr, reuse_port)` sets reuse options before binding, so multiple multicast listeners can share a port.
  Windows multicast listeners use address reuse, and requesting `SO_REUSEPORT` returns `Unsupported` there.
  Every operation that accesses the socket or operating system takes `World`, and `raw_fd()` only reads the stored handle.
  `local_addr(w)` returns the numeric address and actual bound port.
  `send_to(w, data, addr, port)` sends one datagram, and `recv_from(w, buf)` writes directly into caller-owned `Bytes` and returns `(bytes_copied, peer_addr, peer_port)`.
  A short receive buffer discards the datagram's excess, and a zero-byte datagram is a successful receive.
  A zero-capacity buffer consumes one available datagram and returns zero copied bytes with its peer address.
  Windows sockets suppress asynchronous UDP port and network unreachable reports so a failed destination does not interrupt reception from other peers.
  Sockets begin in blocking mode, and `set_nonblocking(w, on)` lets callers receive `ioerr::ErrorKind::WouldBlock` when the socket is not ready.
  A borrowed `raw_fd()` registers with `std/net`'s `Poller`, and callers unregister it before closing the socket.
  `close(w)` closes once even through aliases, and closed handles return `-1` from `raw_fd()` and `InvalidInput` from other operations.
  Call `close(w)` after use, or use `with_bound` to close the socket when its callback returns `Ok` or `Err`.
  Broadcast and IPv4 multicast loop and TTL are socket options.
  IPv4 multicast options and membership require a socket bound to an IPv4 address.
  IPv4 multicast join and leave take a group address and local interface address, and IPv6 membership takes a group address and interface index.
  `netif_addrs(w)` enumerates assigned addresses with interface name, index, address text, address family, loopback flag and up flag.
  Interface enumeration uses `getifaddrs` on POSIX (Android API 24+) and `GetAdaptersAddresses` on Windows.
- **`std/dial`**: TCP and Unix-domain socket connections with a deadline (Go `net.DialTimeout`), in its own package so `std/net` stays pure Pion and buildable without a C compiler or assembler: C glue `std/dial/csrc/dial_posix.c` for macOS / iOS / Linux / Android and `std/dial/csrc/dial_win.c` for Windows (kernel32 + `ws2_32` + CRT, MSVC / MinGW-w64 / `arm64_win`) via `[link.<os>] c_sources` (plus `[link] cc_flags = ["-I../ioerr/csrc"]` for `pion_ioerr.h`), `libpionrt.a` `+0 B`. `tcp_connect_timeout(w, host, port, timeout_ms) -> Result[Int, ioerr::IoError]` resolves `host` (DNS name, IPv4 literal, or IPv6 literal without brackets;
  POSIX `getaddrinfo`, Windows `GetAddrInfoW` on the strict UTF-16 conversion) and connects Happy Eyeballs style (RFC 8305, Go `net.Dialer.FallbackDelay`) under one shared deadline: the addresses are interleaved by family, IPv6 first (`v6₁, v4₁, v6₂, v4₂, …`, each family in resolver order), a non-blocking `connect` is started on the first, and the next one starts when the previous has had 250 ms without an answer or as soon as an attempt fails, without cancelling attempts in flight (at most 8 at once);
  the first socket to connect wins and every other attempt is closed, so a slow or black-holed first address (Windows retries a refused connect for about 2 s, e.g. an IPv6 `localhost` with nothing listening) costs at most 250 ms.
  Single-threaded: POSIX `poll`, Windows `select` on `writefds` and `exceptfds` (which reports refused connects on every Windows version);
  every attempt may run until the shared deadline.
  `timeout_ms <= 0` waits as long as the OS connect does.
  The deadline runs from the call: name resolution cannot be interrupted and may run past it, but the time it takes counts against it, and no attempt starts at or after the deadline.
  The returned socket is blocking, close-on-exec (POSIX `SOCK_CLOEXEC` / `FD_CLOEXEC`) or non-inheritable (Windows `WSA_FLAG_NO_HANDLE_INHERIT`), with `TCP_NODELAY` (and `SO_NOSIGPIPE` on Apple), and works with the runtime `tcp_read` / `tcp_write` / `tcp_close` / `tcp_set_nonblock`, `Poller` and `std/tls` `tls_wrap_fd`. Errors (`std/ioerr`;
  `message` is `connect to <host>:<port> failed: <OS error>`, `... cannot resolve host: <resolver error>` or `connect to <host>:<port> timed out after <n> ms`): an empty host, a host with NUL, a port outside `1..65535` and (Windows) a host that is not valid UTF-8 are `InvalidInput` without a system call;
  a resolver failure has the kind `pion_ioerr_kind_from_gai` gives (`HostNotFound` for a name that does not exist, `HostLookupTemporary` for `EAI_AGAIN` / `WSATRY_AGAIN`, `code` the `EAI_*` / WSA value, or `errno` for `EAI_SYSTEM`);
  the shared deadline passing before every address has failed is `TimedOut`;
  when every address failed (even if the deadline has passed since the last failure), the error is the failure of the **first** address in the interleaved order (Go's primary error, the same whatever order the failures arrived in), mapped from its `errno` / WSA code (`ConnectionRefused`, `NetworkUnreachable`, `HostUnreachable`, ...);
  failures of other attempts are never reported once one connects;
  a failing `poll` / `select` closes the attempts in flight and moves on, and a socket is only returned once `SO_ERROR` is clear and `getpeername` succeeds;
  the runtime `tcp_connect` (IPv4 literals and `localhost`, no deadline) is unchanged.
  `unix_connect_timeout(w, path : String, timeout_ms : Int) -> Result[Int, ioerr::IoError]` connects to a POSIX `AF_UNIX` stream socket by filesystem path.
  An empty path or a NUL byte (including a Linux abstract address) is `InvalidInput` on every platform.
  Windows returns `Unsupported` for other paths.
  POSIX requires room for the trailing NUL in `sun_path` (at most 107 path bytes on Linux, 103 on macOS), otherwise `InvalidInput`.
  The nonblocking connect uses the same deadline and `poll` as TCP (`timeout_ms <= 0` leaves the wait to the OS).
  An expired deadline is `TimedOut`, a missing path `NotFound`, a refused connection `ConnectionRefused` and an immediate `EAGAIN` (e.g. a full Linux listen queue) `WouldBlock`.
  The returned descriptor is blocking and close-on-exec, with `SO_NOSIGPIPE` on Apple and no TCP options.
  Use `tcp_read`, `tcp_write` and `tcp_close` or switch to nonblocking mode with `tcp_set_nonblock` for `std/net`'s `Poller`.
  `unix_listen(w, path : String, backlog : Int) -> Result[Int, ioerr::IoError]` binds and listens on a POSIX `AF_UNIX` stream socket (`backlog <= 0` defaults to `128`).
  It validates `path` identically to `unix_connect_timeout` (`InvalidInput`), never unlinks an existing path (mapping `EADDRINUSE` to `AlreadyExists`), returns a blocking close-on-exec descriptor (with `SO_NOSIGPIPE` on Apple) compatible with `unix_accept`, `tcp_close` and `tcp_set_nonblock` + `Poller`, and returns `Unsupported` on Windows.
  `unix_accept(w, listen_fd : Int, timeout_ms : Int) -> Result[Int, ioerr::IoError]` accepts one connection on `listen_fd` (`InvalidInput` for `listen_fd < 0`).
  `timeout_ms > 0` waits via `poll` under a monotonic deadline (`TimedOut` on expiry, retrying `EINTR`, `ECONNABORTED`, and `EAGAIN`/`EWOULDBLOCK` until the deadline).
  `timeout_ms <= 0` blocks on a blocking `listen_fd` (retrying `EINTR` and `ECONNABORTED`), or returns `WouldBlock` when a nonblocking `listen_fd` has no pending connection (suitable for `Poller` drain loops).
  In multi-acceptor or peer-abort scenarios where `unix_accept` must strictly respect `timeout_ms`, set `listen_fd` nonblocking with `tcp_set_nonblock(w, listen_fd, true)` first.
  The accepted descriptor is blocking and close-on-exec (`accept4(..., SOCK_CLOEXEC)` on Linux, `FD_CLOEXEC` and `SO_NOSIGPIPE` on Apple), compatible with `tcp_read`, `tcp_write` and `tcp_close`, and returns `Unsupported` on Windows.
  `unix_socketpair(w) -> Result[(Int, Int), ioerr::IoError]` creates a connected pair of blocking close-on-exec `AF_UNIX` stream sockets (with `SO_NOSIGPIPE` on Apple), returning `Unsupported` on Windows.
  Cross-platform local stream IPC (`LocalListener` / `LocalConn`, both opaque structs with mutable internal handle and closed state): `local_listen(w, endpoint : String) -> Result[LocalListener, ioerr::IoError]`,
  `local_accept(w, listener : LocalListener, timeout_ms : Int) -> Result[LocalConn, ioerr::IoError]`, `local_connect_timeout(w, endpoint : String, timeout_ms : Int) -> Result[LocalConn, ioerr::IoError]`,
  `local_read(w, conn : LocalConn, max_bytes : Int, timeout_ms : Int) -> Result[Bytes, ioerr::IoError]`, `local_write(w, conn : LocalConn, data : Bytes) -> Result[Int, ioerr::IoError]`,
  `local_write_all(w, conn : LocalConn, data : Bytes) -> Result[Unit, ioerr::IoError]`, `local_close(w, conn : LocalConn) -> Unit`, `local_is_closed(conn : LocalConn) -> Bool`,
  `local_listener_close(w, listener : LocalListener) -> Unit`, and `local_listener_is_closed(listener : LocalListener) -> Bool`.
  On POSIX, `local_*` is backed by filesystem `AF_UNIX` stream sockets (never unlinking existing paths on listen, `AlreadyExists` on duplicate bind, close-on-exec, `SO_NOSIGPIPE` on Apple and `MSG_NOSIGNAL` on Linux).
  The POSIX listening descriptor is nonblocking so `local_accept` always polls before `accept` (keeping `timeout_ms > 0` bounded even under concurrent acceptors), and `local_listener_close` unlinks the socket path only when `lstat` still matches the listener's recorded `(st_dev, st_ino)` and `S_ISSOCK`, allowing immediate re-listen on the same endpoint without removing a path replaced by another process.
  On Windows, `local_*` is backed by overlapped Named Pipes (`kernel32` only, zero extra static DLL imports): `endpoint` accepts `\\.\pipe\<name>` or shorthand `<name>` (normalized to `\\.\pipe\<name>`, rejecting empty names, NUL, invalid `\`/`/` prefixes or separators, `.`/`..`, invalid UTF-8, or names over 256 UTF-16 code units with `InvalidInput`).
  `local_listen` creates the first pipe instance with `PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE`, `PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS`, and a strict private DACL `D:P(A;;GA;;;<UserSid>)(A;;GA;;;SY)` (current process `TokenUser` SID and LocalSystem only, constructed via lazily loaded `advapi32.dll` `OpenProcessToken` / `GetTokenInformation` / `ConvertSidToStringSidW` / `ConvertStringSecurityDescriptorToSecurityDescriptorW` with `LOAD_LIBRARY_SEARCH_SYSTEM32`, failing closed if security descriptor creation fails;
  duplicate bind maps to `AlreadyExists`).
  Because the DACL grants access only to the creating process's `TokenUser` SID and LocalSystem, connections from other local users or lower-privilege accounts are rejected with `PermissionDenied` (matching POSIX owner-only socket permissions).
  `local_accept` recycles or replaces instances that encounter `ERROR_NO_DATA` (client connected and disconnected before accept) or non-timeout errors under the shared deadline, and immediately pre-creates the next instance (without `FILE_FLAG_FIRST_PIPE_INSTANCE`, still enforcing `PIPE_REJECT_REMOTE_CLIENTS` and the private DACL) upon each accepted client so concurrent connectors never observe an `ERROR_FILE_NOT_FOUND` window.
  `local_connect_timeout` opens the pipe with `FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION` and retries `ERROR_PIPE_BUSY` via `WaitNamedPipeW` under the shared monotonic deadline (`TimedOut` on expiry).
  `local_read` returns an empty `Bytes` (`length() == 0`) on clean EOF (POSIX `read == 0`;
  Windows `ERROR_BROKEN_PIPE` or `ERROR_PIPE_NOT_CONNECTED` only, continuing to wait on 0-byte `ReadFile` completions under the shared deadline), `TimedOut` when `timeout_ms > 0` expires (Windows calls `CancelIoEx` and waits for `GetOverlappedResult(..., TRUE)` before releasing the buffer or `OVERLAPPED`), and `InvalidInput` when `max_bytes <= 0`.
  `local_write` and `local_write_all` map broken peer pipes (`EPIPE` / `ERROR_BROKEN_PIPE` / `ERROR_NO_DATA` / `ERROR_PIPE_NOT_CONNECTED`) to `BrokenPipe`.
  `local_close` and `local_listener_close` are idempotent, and operations on a closed `LocalConn` or `LocalListener` return `InvalidInput`;
  as with `std/fs` and `std/tls`, callers must not race `local_close` / `local_listener_close` concurrently with an in-flight `local_accept`, `local_read`, `local_write`, or `local_write_all` on the same handle.
  Not available on Wasm32 (the C glue is native-only).
- **`std/proc`**: subprocesses — the unified `start` / `output` entry points, streaming `Child` management, waiting with timeouts and together with signals, PID operations — and a cross-platform pseudo-terminal (`PtyChild`) with `libpionrt.a` `+0 B` (platform C glue in `std/proc/csrc/proc_posix.c` for macOS/Linux/iOS/Android and `std/proc/csrc/proc_win.c` for Windows — kernel32 + CRT only — via `[link.<os>] c_sources`;
  it depends on `std/ioerr` for its error type and on `std/os` for signals, which costs a program that uses neither `child_wait_event` nor `os` `+96 B`, measured on macOS ARM64 `--release`). Every fallible function fails with `ioerr::IoError` (§7 `std/ioerr`): the original `child_*` / `pty_*` / `exec_inherit` functions moved from `Result[_, String]` in one step, without wrappers, so code that uses an error as a `String` (`"spawn: " + e`) no longer compiles and reads `e.message`, while `?` into a `Result[_, String]` function keeps working through `ioerr`'s `#into`. Provides `SpawnOptions` (`cwd`, `env_set`, `env_unset`, `clear_env`, `new_process_group`, `kill_group_on_reap`, `keep_tree_on_close`, `stdin`, `stdout`, `stderr`;
  its fields are immutable — an options value stays `Send` — so build it with `spawn_options()` and the update syntax, naming only what differs, e.g. `proc::SpawnOptions::{ ..proc::spawn_options(), stdout: proc::Stdio::Null }`: assigning `opts.cwd = ...` does not compile and a literal naming every field is `E_TYPE_MISMATCH` once a field is added;
  `env_set` is a `Map` filled with `opts.env_set.set(k, v)` on such a value;
  `OutputOptions` works the same way from `output_options()`), `ReadChunk` (`Data(Bytes)` / `Timeout` / `Eof`), `ExitStatus` (`Exited(Int)` / `Signaled(Int)`), `child_spawn` + independent piped `stdin`/`stdout`/`stderr` streaming & timeout reads, `child_try_wait`/`child_wait`, process-tree cleanup (`child_terminate_tree`/`child_kill_tree` via POSIX `-pgid` and Windows Job Objects), inherit mode — `child_spawn_inherit(w, argv, opts) -> Result[Child, IoError]` and `exec_inherit(w, argv, opts) -> Result[ExitStatus, IoError]` (spawn + blocking wait + close) run the child on the caller's own `stdin`/`stdout`/`stderr` with no pipes (POSIX `fork` + `execve` without `dup2`;
  Windows inheritable duplicates of the three `GetStdHandle` handles whitelisted through `PROC_THREAD_ATTRIBUTE_HANDLE_LIST`, `CREATE_NO_WINDOW` only when the caller has no console) with the same `PATH`/`PATHEXT` resolution, `.cmd`/`.bat` `cmd.exe /d /s /c` quoting, environment block and `cwd` as `child_spawn`;
  on POSIX the inherit child stays in the caller's process group (a terminal Ctrl+C reaches both, a foreground child may read the terminal) so `child_terminate_tree`/`child_kill_tree` signal its PID only, while on Windows it shares the caller's console (console Ctrl+C / Ctrl+Break reach both) inside a kill-on-close Job Object;
  an inherit `Child` reads `Eof` and rejects `child_write_stdin*`, and `pty_spawn`/`pty_read`/`pty_read_timeout`/`pty_write`/`pty_write_timeout`/`pty_resize`/`pty_wait`/`pty_terminate_tree`/`pty_kill_tree`/`pty_close` (POSIX `posix_openpt` with Linux `EIO -> Eof` handling;
  Windows dynamic ConPTY + overlapped named pipes + `.cmd`/`.bat` quoting). All OS side-effect APIs take `World`.
  - `Child` and `PtyChild` are `Send`. Threads may share copies of the same handle.
    Closing any copy invalidates all copies and wakes blocked stream operations.
    Reads interrupted by close return EOF or an error. Writes may return a partial count or an error.
    Windows also wakes blocked process waits with a closed-handle error. On POSIX an in-progress wait can still wait for the child to exit or for its deadline.
    Closing only stdin wakes writers and leaves the output streams open.
  - `Stdio` (`Inherit` / `Null` / `File(path)` / `Append(path)` / `Pipe`) for `SpawnOptions.stdin` / `stdout` / `stderr` (default `Inherit`): `Null` is `/dev/null` / `NUL`;
    `Pipe` connects the stream to this process (`start` / `output` only — POSIX a close-on-exec `pipe` moved above fd 2, Windows an overlapped named pipe for each stream — the child sees an ordinary pipe —, our ends not inheritable;
    `child_spawn_inherit`, `exec_inherit`, `exec_replace` and `spawn_detached` return `InvalidInput` for it, since nothing would read or write it);
    `File` opens stdin for reading and creates / truncates stdout and stderr;
    `Append` creates or appends (POSIX `O_APPEND`, Windows `FILE_APPEND_DATA`;
    on stdin it reads like `File`). Targets are opened by the parent before the child exists (POSIX `O_CLOEXEC`, moved to a descriptor `>= 3` when the caller had closed a standard stream so that the child's `dup2` onto 0 / 1 / 2 never overwrites another target — pipes get the same treatment — then `dup2` in the child;
    Windows inheritable handles whitelisted through `PROC_THREAD_ATTRIBUTE_HANDLE_LIST`), so a missing stdin file, an empty path, a path holding NUL or an unopenable target is an `Err` naming the stream and no process starts.
    A `cwd` holding NUL is an `Err` for every spawn function (never a silently truncated path);
    Windows converts `cwd` and redirect paths with the strict UTF-8 → UTF-16 conversion (`Err` on invalid UTF-8). Honored by `start`, `output` (for the streams it does not capture), `child_spawn_inherit`, `exec_inherit`, `exec_replace` and `spawn_detached`;
    `child_spawn` (pipes) and `pty_spawn` return `Err` when any stream is not `Inherit`. `new_process_group`: POSIX `setpgid(0, 0)` in the child only, before `execve` (a parent-side `setpgid(pid, pid)` racing it can fail on macOS and leave the child in the caller's group;
    the parent returns only after the exec or the failure record, so the group holds by then, and a failing `setpgid` is a launch `Err` naming the step) for inherit-mode, `start` and `child_spawn` children, after which `child_terminate_tree` / `child_kill_tree` / `child_signal_tree` signal that group instead of the PID;
    such a child is not in the terminal's foreground group, so a terminal Ctrl+C no longer reaches it and a read from the terminal stops it with `SIGTTIN` — run an interactive program without `new_process_group` (Ctrl+C reaches it directly) and bound it with `child_wait_event` + `child_signal_tree` instead;
    Windows `CREATE_NEW_PROCESS_GROUP` (console Ctrl+C no longer reaches the child;
    Ctrl+Break still does). `child_spawn` children and PTY children always lead their own group / session on POSIX: the child itself calls `setpgid(0, 0)` / `setsid()` (PTY: and takes the terminal as its controlling terminal) before `execve`, the parent never also calls `setpgid(pid, pid)` (the two calls race: macOS answers one of them `EPERM` and can leave the exec'd child in the caller's group), and the spawn call returns only after the child's `execve`, so the group exists whenever it returns `Ok`;
    if the child cannot make it, the spawn returns `Err` (`spawn failed: setpgid: ...`;
    `pty_spawn failed: opening the pty: ...` for a PTY child) and no process runs.
    `exec_replace` with `new_process_group` likewise returns `Err` (`exec failed: setpgid: ...`) with everything undone.
    `keep_tree_on_close` (default `false`): `child_close` lets go of the child's tree without ending it, as `child_close` always does on POSIX.
    Windows: the kill-on-close limit is taken off the child's Job Object before its handle is closed, so a daemon the child started keeps running;
    until the close, `child_kill_tree` and this process ending still end the tree.
    A child that runs in no Job Object of ours has nothing for it to do, and its spawn does not fail.
    `spawn_detached`, `exec_replace` and `pty_spawn` refuse it (`InvalidInput`), and so does `kill_group_on_reap: true` beside it, since `child_close` may itself be the reap, which ends the tree first.
    `kill_group_on_reap` (default `false`): when this process reaps the child — any wait, `child_try_wait` or `child_close` that collects its status — what is left of its process group is killed first.
    POSIX: the child is seen as exited with `waitid(WNOWAIT)`, the group gets `SIGKILL` while the unreaped zombie still holds the group id (so it cannot belong to an unrelated process), then `waitpid` collects the status;
    every reap of a `Child` goes through that one C function (`reap_now`), which the `std/proc` E2E checks in the source.
    Windows: `TerminateJobObject` on the child's Job Object once its exit code is read.
    The status reported is the child's own, and a child reaped by someone else (`ECHILD`) gets nothing sent.
    `child_communicate` and `output` reap the child as soon as it exits (see `child_communicate`), so a grandchild still in its process group that holds a captured pipe does not keep them waiting;
    one that left the group (`setsid`, a shell's `set -m`) is not killed and holds them until it closes the pipe or the deadline passes, and `output` then reports `TimedOut` saying that the child itself exited.
    Precondition, for this and for `child_terminate`: `std/proc` is the only reaper of the children it starts.
    Code in the same process that reaps any child (`wait(-1)`, `SIGCHLD` set to `SIG_IGN`, `SA_NOCLDWAIT`) can reap the child between the `waitid(WNOWAIT)` that sees it exited and the signal to its group, and there is no system call that signals a process group by a pidfd;
    then "never an unrelated process group" is no longer guaranteed, and the `ECHILD` check is best effort only (the tests reap the child with `waitpid` before the call, which checks that case, not the race).
    Killing the group is best effort for members the caller may not signal (POSIX `EPERM`;
    Windows a failing `TerminateJobObject`): the reap still reports the child's status, and that failure is not reported.
    Windows: a child that asked for it and cannot be put in a Job Object is ended and the spawn fails, never a handle without the guarantee.
    It needs a group of its own (`new_process_group: true`, or `child_spawn` / `pty_spawn`, which always make one) and a handle this process reaps (`start`, `output`, `child_spawn`, `child_spawn_inherit`, `exec_inherit`, `pty_spawn`): without a group, or with `exec_replace` or `spawn_detached`, it is `InvalidInput`.
    `pty_spawn`: the PTY child leads its own session and process group (POSIX) and runs in a kill-on-close Job Object (Windows), so `pty_wait`, `pty_try_wait` and `pty_close` reap it through the same `reap_now` / `record_exit` and end what is left of the group, e.g. a grandchild that ignores `SIGTERM` and the `SIGHUP` of the session leader's exit;
    `keep_tree_on_close` beside it stays `InvalidInput`.
    Windows `std/proc` Job Objects carry `JOB_OBJECT_LIMIT_BREAKAWAY_OK` next to `KILL_ON_JOB_CLOSE` (never `JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK`), so a descendant may leave the job only by asking for `CREATE_BREAKAWAY_FROM_JOB` explicitly (`spawn_detached`);
    the cost is that `child_terminate_tree` / `child_kill_tree` and the job's kill-on-close at handle close or parent exit no longer reach such a descendant, while every descendant that did not ask (e.g. a grandchild started by a shell) still ends with the tree.
  - PTY writes with a deadline: `pty_write_timeout(w, pty, data, timeout_ms) -> Result[Int, IoError]` and `pty_write_str_timeout(w, pty, s, timeout_ms)` never hold the caller longer than `timeout_ms` when the child does not read its terminal (a PTY's input buffer is bounded, from a few KiB to several hundred KiB depending on the system).
    `timeout_ms >= 0` waits at most that long on the monotonic clock for room, writes what fits and returns the count (`1..data.length()`;
    the caller writes the rest with another call);
    no room by the deadline is `TimedOut` with nothing written (`timeout_ms == 0`: no room right now).
    Empty `data` is `Ok(0)` (as `pty_write`, before the handle is looked at);
    `timeout_ms < 0` is `pty_write`, which blocks until all of `data` is written.
    A terminal closed on the child's side or a child gone is the write's own error (Linux `EIO`, `BrokenPipe`, ...), never `TimedOut`;
    a closed `PtyChild` is `InvalidInput`.
    POSIX: the master is `O_NONBLOCK` (the child's slave is not) and the blocking `pty_read` waits in `poll()` on `EAGAIN` (no busy loop).
    Every PTY write calls `poll()` before `write()` (`timeout_ms < 0`: as long as it takes;
    `0` or a passed deadline: one look);
    `POLLHUP`, with or without `POLLOUT`, is `EIO` ("the terminal was hung up") even when the input is not full (Linux then reports `POLLOUT | POLLHUP` and a `write()` would succeed into a terminal nobody reads), so a write after the terminal's last holder exited is never `Ok` and never `TimedOut`, and a `pty_write` blocked in another thread returns `EIO` once it exits;
    `POLLERR` / `POLLNVAL` go to `write()`, whose own error is reported.
    Bytes written before an error or the deadline are returned as the count (the error comes back on the next call).
    `child_write_stdin` on a pipe stays one `write()` retried on `EINTR`.
    Windows: the ConPTY input is an overlapped named pipe on our side (ConPTY reads an ordinary synchronous end);
    at the deadline the pending `WriteFile` is cancelled with `CancelIoEx` and `GetOverlappedResult(..., TRUE)` waits until the kernel gives the `OVERLAPPED` and the buffer back, bytes taken before the cancel are returned as written, none is `TimedOut`.
    ConPTY's host may keep reading input into its own buffer, so on Windows a child that does not read may not fill it.
  - Signals in children (POSIX): every launch (`start`, `output`, `child_spawn`, `child_spawn_inherit`, `exec_inherit`, `pty_spawn`, `spawn_detached`) blocks all signals in the calling thread around `fork` (`pthread_sigmask`, restored before the call returns, so the caller's mask is unchanged), and the child, before `execve`, resets every caught signal to `SIG_DFL` (as glibc `posix_spawn` and Rust do): a signal arriving between `fork` and `execve` can never run a handler of the parent's (e.g. `std/os` writing its self-pipe) in the child.
    Then the child restores the caller's mask (`spawn_detached`: an empty mask). Children keep the caller's ignored signals (a background job started with `SIGINT` / `SIGQUIT` ignored stays so — POSIX shell semantics);
    `pty_spawn` children start a new terminal session with `SIGINT` and `SIGQUIT` reset to `SIG_DFL` (as tmux / expect do), so Ctrl+C on the PTY reaches the program even when the caller runs with them ignored.
    Every child gets `SIGPIPE` back at `SIG_DFL`. `exec_replace` replaces this process: `execve` itself resets caught handlers and keeps the mask.
  - Launch errors (every launching entry point). A step that fails in the child after `fork` (`dup2` of a stream, `chdir`, `execve`, `setsid`, opening the PTY) sends `{step, errno}` back over a close-on-exec pipe;
    the parent reaps the child and names the step in the message (`spawn failed: chdir /x: No such file or directory`, `spawn failed: exec /bin/x: Permission denied`). Kinds: `NotFound` — the program does not exist, is in no `PATH` directory (directories in `PATH` named like it are skipped, as bash and Go do), `PATH` is empty, or the `cwd` does not exist;
    `PermissionDenied` — the file has no execute permission (`EACCES`;
    also when `PATH` holds only a non-executable file of that name, which a shell reports as 126);
    `IsADirectory` — the program is a directory (`execve`'s `EACCES` refined with `stat`;
    Windows: a directory named with a separator);
    `InvalidData` — not an executable format (`ENOEXEC`;
    Windows `ERROR_BAD_EXE_FORMAT` and friends) or a `#!` interpreter / program loader that does not exist (`execve`'s `ENOENT` on a file that exists;
    a shell says "bad interpreter", 126);
    `NotADirectory` — the `cwd` (or a path component) is a file (Windows checks the `cwd` with `GetFileAttributesW` before `CreateProcessW`, which answers `ERROR_DIRECTORY` for both cases);
    `InvalidInput` — an empty `argv`, a NUL in an argument, the `cwd`, a `Stdio` path, an environment key or value, an empty environment key or one holding `=`, or `Stdio::Pipe` where it does not apply.
    **Behavior change for the original entry points:** `child_spawn`, `child_spawn_inherit`, `exec_inherit` and `pty_spawn` now refuse an argument or environment entry holding NUL (and a key that is empty or holds `=`) instead of passing it cut at the NUL (`["rm", "a\0 -rf"]` ran `rm a`);
    no process starts.
    `exit_code_for_spawn_error(e) -> Int` maps a launch error to the shell's convention: `127` for `NotFound`, `126` for everything else.
    The matrix (`std/proc/start_test.pion` "matrix: launch error kinds for every entry point";
    NF `NotFound`, PD `PermissionDenied`, ID `IsADirectory`, IV `InvalidData`, ND `NotADirectory`, II `InvalidInput`, — not applicable):

    | situation | `start` | `output` | `exec_replace` | `spawn_detached` | `look_path` |
    | --- | --- | --- | --- | --- | --- |
    | program missing (path or `PATH` name) | NF | NF | NF | NF | NF |
    | no execute bit (POSIX) | PD | PD | PD | PD | PD |
    | only a non-executable file in `PATH` (POSIX) | PD | PD | PD | PD | PD |
    | a directory | ID | ID | ID | ID | ID |
    | a directory in `PATH` | NF | NF | NF | NF | NF |
    | not an executable format | IV | IV | IV | IV | ok¹ |
    | missing `#!` interpreter (POSIX) | IV | IV | IV | IV | ok¹ |
    | `cwd` missing | NF | NF | NF | NF | — |
    | `cwd` is a file | ND | ND | ND | ND | — |
    | empty `argv` / name | II | II | II | II | II |
    | NUL in an argument / name | II | II | II | II | II |
    | `PATH` empty, or only missing directories | NF | NF | NF | NF | NF |

    ¹ `look_path` checks the execute bit (Windows: a `PATHEXT` extension), not the file's contents.
    Windows has no execute bit: a data file named with a separator runs into `ERROR_BAD_EXE_FORMAT` (IV) and `look_path` refuses its extension (PD);
    it has no `#!` either.
    A CLI that hands over to another program and wants to end as a shell would writes `match proc::exec_replace(w, argv, opts) { Ok(_) => 0, Err(e) => { io_eprintln(w, e.message); proc::exit_code_for_spawn_error(e) } }` (`std/proc/e2e/app` mode `become`: missing 127, directory or non-executable 126).
  - `start(w, argv, opts) -> Result[Child, IoError]` (Go `exec.Cmd.Start`, Rust `Command::spawn`): the unified launch.
    Each of `stdin` / `stdout` / `stderr` is chosen on its own (`Inherit`, `Null`, `Pipe`, `File`, `Append`), with `cwd`, the environment and `new_process_group` as for the other entry points.
    A `Pipe` stream is used through the existing `child_read_stdout*` / `child_read_stderr*` / `child_write_stdin*` / `child_close_stdin` / `child_communicate`;
    a stream that is not a pipe reads `Eof` and refuses writes.
    Like `child_spawn_inherit` the child shares this process's process group (POSIX) / console (Windows, `CREATE_NO_WINDOW` only when this process has none) unless `new_process_group`;
    on POSIX `child_kill_tree` / `child_terminate_tree` / `child_signal_tree` signal its group when it leads one, else its PID;
    on Windows it runs in a kill-on-close Job Object (`JOB_OBJECT_LIMIT_BREAKAWAY_OK`, as below), so those end the whole tree.
    `child_spawn` is `start` with three `Pipe`s in a new process group and, on Windows, never on this console (`CREATE_NO_WINDOW`);
    `child_spawn_inherit` is `start` without `Pipe`. All three share one launch path (POSIX `fork` + `execve`;
    Windows `CreateProcessW` with the three standard handles whitelisted through `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` — `child_spawn` children used to inherit every inheritable handle of the process).
  - `output(w, argv, opts, oo : OutputOptions) -> Result[Output, IoError]` (Go `cmd.Output()`, Rust `Command::output`): `start`, then one multiplexed wait that writes `oo.stdin_data` while it reads the captured streams (the `child_communicate` machinery: POSIX `poll`, stdin in `PIPE_BUF` pieces only after `POLLOUT`;
    Windows the same loop over overlapped handles — at most one read or write per stream in flight — waiting with `WaitForMultipleObjects`, no helper thread), so a child filling one pipe while another is pending never deadlocks;
    then the exit status (`child_wait_timeout` with what is left of the deadline). `OutputOptions` (`output_options()`: `stdin: Stdio::Null`, `stdin_data` empty, `capture_stdout: true`, `capture_stderr: true`, `max_bytes: 67108864`, `timeout_ms: -1`): a captured stream is a pipe into `Output.stdout` / `stderr`;
    a stream not captured goes where `opts` says (`capture_stderr: false` with the default `stderr: Inherit` shows a tool's errors while its result is captured);
    `oo.stdin` is the child's stdin (`Pipe` feeds `stdin_data` and then closes it;
    `stdin_data` with any other `stdin` is `InvalidInput`;
    `SpawnOptions.stdin` is not used). `Output { status : ExitStatus, stdout : Bytes, stderr : Bytes }`. A captured stream past `max_bytes` (`>= 0`, else `InvalidInput`;
    at most one byte more is read on POSIX, one 64 KiB read on Windows) ends the run with `FileTooLarge` (`child stdout exceeded the 4096-byte limit`);
    `timeout_ms` passing ends it with `TimedOut`;
    both kill the child, reap it, return at once (without waiting for the pipes to close, which a grandchild may still hold) and append the last 2 KiB the child wrote to a captured stderr to the message (cut at a character boundary, invalid UTF-8 as U+FFFD, control characters other than newline and tab as `?`) — nothing is silently truncated and no partial output is returned.
    Which processes die follows the child's process group, exactly as for `child_kill_tree`: on POSIX, with `new_process_group: true` its whole group (every process it started that stayed in the group), without it the child alone, so grandchildren keep running (Go's `cmd.Output` with a context and Python's `subprocess.run(timeout=)` behave the same);
    on Windows always the whole tree (the child's Job Object). `output` never puts the child in a group of its own: a child in its own group is not in the terminal's foreground group, so a terminal Ctrl+C reaches only this process, and if this process then exits by the default action the group runs on unattended.
    To bound a command that starts processes of its own, set `new_process_group: true` and forward signals yourself — `start` + `child_wait_event_until`, the wrapper example below.
    For partial output or streaming, the loop is:

    ```pion
    let c = proc::start(w, argv, proc::SpawnOptions::{ ..proc::spawn_options(), stdout: proc::Stdio::Pipe })?
    let sb = StringBuilder()
    let deadline = proc::deadline_after(w, 5000) // the monotonic clock: a wall-clock step cannot stretch it
    while true {
      let left = (deadline - proc::monotonic_ms(w)).to_int()
      if left <= 0 { break }
      match proc::child_read_stdout_timeout(w, c, 65536, left)? {
        proc::ReadChunk::Data(b) => sb.write_string(b.to_string()) // what it printed so far
        proc::ReadChunk::Eof => break
        proc::ReadChunk::Timeout => break
      }
    }
    let st = match proc::child_wait_timeout(w, c, 0)? {
      Some(st) => st
      None => proc::child_terminate(w, c, 1000)? // still running: show `sb`, then stop it
    }
    proc::child_close(w, c)
    ```
  - `ExitStatus` (`Exited(code)` / `Signaled(sig)`): `success()` (`Exited(0)`), `code() -> Option[Int]`, `signal() -> Option[Int]` (Rust `ExitStatus::code` / `ExitStatusExt::signal`), `shell_code() -> Int` — the shell's `$?` in `0 ..= 255`: an exit code's low 8 bits (`exit(256)` is `0`), `os::exit_code_for_signal(sig)` = `128 + sig` for a signal.
    POSIX exit codes are `0 ..= 255`;
    Windows has no signals — every child is `Exited` with its 32-bit exit code (`0xC0000005` is a negative `Int`, `shell_code` keeps its low byte), `child_kill_tree` gives `137`, `child_signal_tree` / `pid_signal` `128 + sig`.
  - `child_wait_timeout(w, child, timeout_ms) -> Result[Option[ExitStatus], IoError]`: `Some(st)` once the child ended (reaped;
    `child_wait` then returns the same status), `None` when it is still running at the deadline (`0` only checks, `< 0` waits forever). It blocks on the kernel's exit notification, as `pid_wait_exit` does (Linux `pidfd_open` + `poll`, macOS `kqueue` `EVFILT_PROC` / `NOTE_EXIT`), then `waitpid`;
    Windows `WaitForSingleObject` on the process handle;
    only without a notification (old kernel, seccomp) it checks `waitpid(WNOHANG)` with a 1 ms .. 20 ms backoff.
    Our unreaped child's PID cannot be reused, so the notification is for that very process.
  - `child_wait_event(w, child, timeout_ms) -> Result[WaitEvent, IoError]`, `WaitEvent` = `Exited(ExitStatus)` / `Signal(Int)` / `Timeout` (Go's `select` over `cmd.Wait`, a signal channel and `time.After`;
    `timeout_ms < 0` waits forever, `0` only checks) and `child_wait_event_until(w, child, deadline : Int64)` — the same until an absolute deadline in milliseconds on the monotonic clock `monotonic_ms(w)` (`clock_monotonic_us() / 1000`), `NO_DEADLINE` (the largest `Int64`) for none, a deadline already passed only checks;
    `deadline_after(w, timeout_ms)` gives `monotonic_ms + timeout_ms`, or `NO_DEADLINE` for a negative timeout.
    In a loop over a deadline use the `_until` form: a relative timeout computed as `deadline - now` turns negative once the deadline passed, and a negative `timeout_ms` means forever.
    `child_wait_until(w, child, deadline) -> Result[Option[ExitStatus], IoError]` is the same for `child_wait_timeout`. `child_wait_event` is one wait, no extra thread, no polling — Linux `poll` on a pidfd and `std/os`'s self-pipes, macOS one `kqueue` with `EVFILT_PROC` / `NOTE_EXIT` and `EVFILT_READ` on the pipes, Windows `WaitForMultipleObjects` on the process handle and `std/os`'s events (lowest index first: a child exit is reported before a signal that arrived with it);
    without an exit notification a `waitpid` backoff that still wakes on the pipes at once.
    The pipes / events come from `std/os` (`pion_os_signal_handles`, a C entry point of `std/os` outside its Pion API, kept stable for this use and pinned by `std/os/os_test.pion` and the `std/proc` e2e: `-1` / `0` until `install_terminate_handler` / `signal_notify` created them, unchanged afterwards);
    they are never read here.
    `Signal(n)` covers both `std/os` signal APIs, which differ: a signal subscribed with `os::signal_notify` is taken from its queue exactly as `os::signal_wait` takes it, so every arrival is reported, once (afterwards `signal_wait` does not see it);
    `os::install_terminate_handler` records only the first termination signal, a state in `std/os` (`terminated_signal` / `wait_terminated` keep reporting it), and `child_wait_event` reports it at most once per `Child` (a mark on the child) and then no longer waits on it;
    a signal subscribed both ways is reported once per arrival (reporting it as the termination signal also drops that arrival from the `signal_notify` queue through `pion_os_signal_take`, a `std/os` C entry point outside its Pion API) — so a loop that forwards each `Signal` and waits on never spins and never forwards the same signal twice.
    A wrapper that must see every later signal too subscribes with `os::signal_notify` (recommended). With neither installed no `Signal` ever comes (each signal has its default action). Do not run `os::wait_terminated` on another thread meanwhile: it drains the termination pipe this waits on.
    A wrapper that runs a program, forwards each signal and gives up after a deadline (`std/proc/e2e/app` `forward_loop` runs it against a child that ignores `SIGTERM`: one forward, the grace period, `SIGKILL`, at most a handful of calls):

    ```pion
    os::signal_notify(w, [os::SIGINT, os::SIGTERM])?
    let c = proc::start(w, argv, proc::SpawnOptions::{ ..proc::spawn_options(), new_process_group: true })?
    let mut deadline = proc::deadline_after(w, timeout_ms) // timeout_ms < 0: no deadline
    let mut stopping = false
    let mut st = proc::ExitStatus::Exited(0)
    while true {
      match proc::child_wait_event_until(w, c, deadline)? {
        proc::WaitEvent::Exited(s) => { st = s; break }
        proc::WaitEvent::Signal(sig) => {
          if stopping {
            proc::child_signal_tree(w, c, proc::SIGKILL)? // a second signal in the grace period: kill now
          } else {
            proc::child_signal_tree(w, c, sig)? // forward, keep waiting
          }
        }
        proc::WaitEvent::Timeout => {
          if stopping {
            proc::child_signal_tree(w, c, proc::SIGKILL)? // the grace period ran out
            deadline = proc::NO_DEADLINE
          } else {
            proc::child_signal_tree(w, c, proc::SIGTERM)? // the deadline: stop it, still watching signals
            stopping = true
            deadline = proc::deadline_after(w, 2000)
          }
        }
      }
    }
    proc::child_close(w, c)
    st.shell_code() // main's return value
    ```
  - `child_signal_tree(w, child, sig) -> Result[Unit, IoError]` (Go `syscall.Kill(-pgid, sig)`, Rust `killpg`): POSIX `kill(-pgid, sig)` when the child leads a process group (`child_spawn`, `new_process_group`, PTY children), else `kill(pid, sig)`;
    `Ok` when the child was already reaped or nothing is left (`ESRCH`);
    `InvalidInput` for a signal outside `0 ..< NSIG`. Windows: `SIGTERM` / `SIGKILL` end the whole tree (`TerminateJobObject`, else `TerminateProcess`) with exit code `128 + sig`;
    `SIGINT` is `GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, pid)` to the child's process group, which needs `new_process_group` (else `Unsupported`) and a console the child shares (a `child_spawn` child has none: the OS error);
    a `std/os` handler in the child sees it as `SIGINT`;
    `0` does nothing;
    any other signal is `Unsupported`. `child_terminate(w, child, grace_ms) -> Result[ExitStatus, IoError]` (the `Child` counterpart of `pid_terminate`): `SIGTERM` to the tree, then up to `grace_ms` (negative counts as `0`) for the child itself to exit;
    once it has exited or the grace period is over, whatever is left in its process group gets `SIGKILL`.
    On POSIX the child mutex protects both the `reaped` check and signal delivery against concurrent reaping.
    An exited child holds the group id until reaped. If another thread has already reaped it through this handle, the cached status is returned without signalling the old group id.
    Otherwise the child is reaped (up to 5 s more, `TimedOut` if it is still there) and its status returned.
    The signal reaches processes still in the child's process group;
    processes that left the group (`setsid`, `setpgid`) are not reached, the same rule as a PID namespace whose init exits or a Windows Job Object.
    A child reaped already (`child_wait` and friends) returns its status and nothing is sent (what it left behind is no longer this handle's);
    a child reaped by someone else (`SIGCHLD` ignored, another `waitpid` in the process) gets nothing either, since its group id may name other processes by then, and the call returns the reap's error;
    an inherit-mode child (no group of its own) is signalled by PID only.
    Windows: the `SIGTERM` step already ends the tree (`143`). It does not watch for signals while it waits (nor does `child_wait_timeout`): a wrapper where a second Ctrl+C kills at once sends `SIGTERM` itself and waits out the grace period with `child_wait_event_until`, as in the example above.
  - `child_communicate(w, child, input : Bytes, timeout_ms) -> Result[Communicated, IoError]` (`Communicated { stdout : Bytes, stderr : Bytes, stdin_written : Int64, timed_out : Bool }`): writes `input` to the child's stdin pipe while reading its stdout and stderr pipes in one multiplexed wait — POSIX `poll`, writing at most `PIPE_BUF` bytes after each `POLLOUT` so a write never blocks;
    Windows the same loop over overlapped handles — the stdin pipe of a `child_spawn` / `start` child is an overlapped named pipe on the parent side (the child sees an ordinary pipe;
    `child_write_stdin` still blocks until written) — waiting with `WaitForMultipleObjects`;
    every round starts at most one read or write per stream and checks the deadline, so no stream can starve another or outlive the deadline, and no helper thread is involved — until both outputs reach EOF and the input is fully written or the child closed its stdin (a broken pipe / `POLLHUP` is not an error: `stdin_written` < `input.length()` says how much the pipe took), or until `timeout_ms` passes (`< 0`: no limit;
    `timed_out`, with the output received so far — including one last non-blocking read per open stream — returned at once). On every return the child's stdin is closed;
    stdout / stderr stay open (`child_read_*` reads later output;
    a repeated call writes nothing and collects it) and the child is neither waited for nor signaled (after a timeout it keeps running until `child_kill_tree` / `child_wait`), except with `kill_group_on_reap`: then the child's exit is one more event of the same wait (pidfd / kqueue `NOTE_EXIT`, else `waitid` between 20 ms slices;
    Windows the process handle), and once it has exited it is reaped there — what is left of its group is killed, and with it the pipe ends a grandchild held — and the outputs are still read to EOF, so nothing written before is lost.
    Without the option a grandchild that inherited a captured pipe holds the call until it exits or `timeout_ms` passes (`output` and `std/cmdtest` alike). A stream that is not a pipe counts as already at EOF;
    `InvalidInput` for a closed handle or a PTY child, the OS error for a failing read (nothing returned then). On Windows a zero-byte write by the child to its stdout / stderr pipe reads as the end of that stream (as for `child_read_stdout` / `child_read_stderr`). The C function (`pion_proc_communicate`, contract at the top of `std/proc/csrc/proc_posix.c`) also takes `max_bytes` per output stream — past it, it stops reading (POSIX at most one byte past, Windows at most one 64 KiB buffer), takes one last non-blocking read of the other output stream (what already waits in its pipe, e.g. the stderr lines printed just before the flood), and returns the output so far with a `FileTooLarge` record — which `output` uses.
    Every failure of that C function, like every other `std/proc` C entry point, leaves a `std/ioerr` record in `err_buf` (`-1`: an error, nothing returned;
    `-2`: past `max_bytes`, the output so far in `slots`): callers tell the two apart by the return code, never by the record.
  - `exec_replace(w, argv, opts) -> Result[Unit, IoError]`: replaces this process (Rust `CommandExt::exec`, Go `syscall.Exec`) and never returns on success;
    `Err` only when the program could not be started, with every change undone: the `cwd` (saved with `open(".")` before moving — if it cannot be saved, nothing moves and that is the `Err`), the standard fds, the process group (`new_process_group`: `setpgid(0, old)`) and the `SIGPIPE` disposition.
    Resolution, environment, `cwd`, `Stdio` (not `Pipe`) and `new_process_group` as for `child_spawn_inherit`, error kinds as in the launch-error table;
    C stdio is flushed (`fflush(NULL)`) first.
    POSIX: `execve` in place — same PID, open standard streams, `SIGPIPE` reset to `SIG_DFL` (the runtime ignores it), caught handlers (e.g. `std/os`) revert to the default and ignored signals stay ignored;
    on failure the `cwd` (`fchdir`), standard fds, process group and `SIGPIPE` disposition are restored.
    Windows has no exec: the program runs on this console and these standard handles outside any Job Object of ours (it stays in a job this process itself was started in), a handler routine registered for the wait (not `SetConsoleCtrlHandler(NULL, TRUE)`, which children inherit) leaves console Ctrl+C / Ctrl+Break to the child, and this process then exits with the child's exit code (`ExitProcess`, after `fflush(NULL)`);
    the PID differs.
  - `spawn_detached(w, argv, opts) -> Result[Int, IoError]`: starts `argv` so that it survives this process and returns its PID.
    Standard streams default to the null device (`Inherit` is treated as `Null`;
    `Pipe` is `InvalidInput`);
    error kinds as in the launch-error table (a step that failed in the program's own child reports that step). POSIX: double `fork` — the intermediate child calls `setsid` (new session and group, no controlling terminal), forks the program and exits at once, so the program is re-parented to init / launchd immediately and never becomes our zombie;
    the program starts with an empty signal mask and default `SIGPIPE` / `SIGHUP`;
    exec failures and the PID come back over a close-on-exec pipe.
    Windows: `DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP` (no console, not reached by our console's events), only the three standard handles inherited, `CREATE_BREAKAWAY_FROM_JOB` when this process is in a Job Object (so a `std/proc` parent's kill-on-close job does not take it down);
    a job that refuses breakaway (no `JOB_OBJECT_LIMIT_BREAKAWAY_OK`;
    some CI runners, service managers and terminals start programs in such a job) makes every `spawn_detached` fail: kind `Unsupported` (not `PermissionDenied`: no file permission is involved), code `5`, message `spawn_detached: this process's Job Object does not allow breakaway (CREATE_BREAKAWAY_FROM_JOB refused), so the child could not outlive it`. On iOS, where apps may not fork, spawning returns the `fork` error.
  - PID operations (any process, not only our children;
    PIDs are reused, so these are meaningful only while the caller knows its target): `pid_signal(w, pid, sig) -> Result[Unit, IoError]` (POSIX `kill`, signal `0` checks existence and permission;
    Windows `SIGTERM` / `SIGKILL` both `TerminateProcess` with exit code `128 + sig`, every other signal `Unsupported`;
    `pid <= 0` and an invalid signal are always `InvalidInput`, never a process-group or broadcast signal;
    a missing process is `NotFound` — `ESRCH` / `OpenProcess`'s `ERROR_INVALID_PARAMETER` — and someone else's `PermissionDenied`, with the OS text);
    `pgid_signal(w, pgid, sig) -> Result[Unit, IoError]` (POSIX `kill(-pgid, sig)`, signal `0` checks existence and permission;
    `pgid <= 0`, `pgid == 1` (preventing broadcast `kill(-1, ...)`), and `sig < 0 || sig > 64` are always `InvalidInput`;
    on Apple `EPERM` against an all-zombie process group maps to `NotFound` (`ESRCH`);
    Windows returns `Unsupported` after validating `pgid` and `sig`);
    `pid_alive(w, pid) -> Bool` (POSIX `kill(pid, 0)` with `EPERM` counting as alive, and a zombie — exited, not yet reaped — counting as dead: our own child through `waitid(P_PID, WEXITED | WNOHANG | WNOWAIT)`, which leaves its status to `child_wait`, anyone else's through Linux `/proc/<pid>/stat` state `Z` / `X` or macOS `sysctl(KERN_PROC_PID)` `SZOMB`, so it agrees with `pid_wait_exit` when a subreaper has not reaped the process yet;
    Windows `OpenProcess(SYNCHRONIZE)` + a 0 ms wait, access denied counting as alive;
    `false` for `pid <= 0`);
    `pid_wait_exit(w, pid, timeout_ms) -> Result[Bool, IoError]` (`Ok(true)` once the process exited, `Ok(false)` at the timeout, `< 0` waits forever, `0` only checks;
    Linux `pidfd_open` + `poll`, macOS `kqueue` `EVFILT_PROC` / `NOTE_EXIT` (then `pid_alive` is re-checked: the note can fire a moment before the process is a zombie), Windows `WaitForSingleObject` on the process handle;
    where none is available — old kernel, seccomp, a Windows process we may not open for waiting (`ERROR_ACCESS_DENIED`) — it polls `pid_alive` with a 1 ms .. 20 ms backoff, so every platform answers `Ok(false)`, never `Err`, for a live process it may not touch;
    a PID that does not exist is `Ok(true)`;
    `InvalidInput` for `pid <= 0`);
    `pid_terminate(w, pid, grace_ms) -> Result[Unit, IoError]` (`SIGTERM`, wait up to `grace_ms` — a negative value counts as `0`, never as forever — then `SIGKILL` and wait up to 5 s;
    Windows sends no second signal: `SIGTERM` already was `TerminateProcess`, so it waits up to `max(grace_ms, 5000)` ms;
    `Ok` once gone, also when it was already gone;
    `TimedOut` when it is still there at the end);
    `pid_exe(w, pid) -> Result[String, IoError]` (the absolute path of the executable the process runs: Linux / Android `readlink("/proc/<pid>/exe")`, a binary deleted or replaced since it started keeping the kernel's ` (deleted)` suffix;
    macOS `proc_pidpath`;
    Windows `OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION)` + `QueryFullProcessImageNameW`;
    `NotFound` for a missing process and for one without an executable — a kernel thread, a zombie, an exited process whose handle someone still holds, the Windows System process;
    `PermissionDenied` when it is not ours to inspect — Linux `EACCES` on another user's process;
    `InvalidInput` for `pid <= 0`;
    iOS `Unsupported`. No process enumeration and no command line of another process: neither Go's nor Rust's standard library has them and the platforms differ too much);
    `pid_start_time(w, pid) -> Result[Int64, IoError]` (an opaque value fixed when the process started, for telling processes apart, not a wall-clock time: the same every time it is read during one process's life — so it does not move when the system clock is set — and different for a later process that reuses the PID;
    Linux / Android field 22 of `/proc/<pid>/stat`, clock ticks after boot, counted after the last `)` since the name may hold spaces and parentheses;
    macOS / iOS `sysctl(KERN_PROC_PID)` `p_starttime` in microseconds;
    Windows `GetProcessTimes` creation time in 100 ns units;
    not comparable across machines or reboots;
    errors as for `pid_exe`, a zombie being `NotFound`). A pid file that survives PID reuse stores both, and `stop` compares before it signals:

    ```pion
    // start: write "<pid> <start time>"
    let pid = proc::spawn_detached(w, argv, opts)?
    let t = proc::pid_start_time(w, pid)? // NotFound: it already exited (maybe successfully, a quick program), not a failed start
    fs_write(w, pid_file, pid.to_string() + " " + t.to_string())?
    // stop: only the very process we started
    match proc::pid_start_time(w, pid) {
      Ok(now) => if now == t { proc::pid_terminate(w, pid, 5000)? } // else: the PID was reused, leave it alone
      Err(e) => if !ioerr::is_not_found(e) { return Err(e.message) } // not found: already gone
    }
    ```

    The short window between `spawn_detached` and `pid_start_time` — the program exiting in between, which for a quick program is a normal, successful end, not a failed start (a failed start is `spawn_detached`'s own `Err`) — gives `NotFound`: treat it as "already gone". `parent_pid(w) -> Int` (POSIX `getppid`;
    Windows the creating process from a `CreateToolhelp32Snapshot`, `0` if not found — it may have exited);
    and the constants `SIGHUP` / `SIGINT` / `SIGKILL` / `SIGTERM` (`1` / `2` / `9` / `15`).
  - `look_path(w, name) -> Result[String, IoError]` (Go `exec.LookPath`): the absolute path the spawn functions would run for `name` under the current environment.
    A name containing a path separator (POSIX `/`;
    Windows `\`, `/` or `:`) is checked as is and made absolute against the cwd (POSIX) / with `GetFullPathNameW` (Windows);
    a bare name is searched in `PATH` (POSIX `/usr/bin:/bin` when `PATH` is unset;
    an empty entry is the cwd;
    directories are skipped). Windows tries, in each `PATH` directory, the `PATHEXT` extensions (default `.COM;.EXE;.BAT;.CMD`) before the bare name — an npm directory holding the POSIX script `npm` and `npm.cmd` resolves to `npm.cmd` — and the result must end in a `PATHEXT` extension.
    `InvalidInput` for an empty name or one holding NUL (or, on Windows, invalid UTF-8), `NotFound` for a missing file or a name in no `PATH` directory, `IsADirectory`, and `PermissionDenied` for a file that is not executable (POSIX `access(X_OK)`, also when `PATH` holds only such a file;
    Windows an extension outside `PATHEXT`) — the kinds a launch of that name fails with.
  - Wasm32: like `std/os`, `std/proc` has no `[link.wasm]` glue;
    its `extern "C"` functions stay unresolved host imports, so a Wasm32 program must not call it.
    iOS / Android build the POSIX glue: an iOS app may not `fork`, so every launch returns the `fork` error there;
    `pid_exe` is `Unsupported` on iOS.
- **`std/term`**: the `World` layer under terminal UIs and prompts (the `golang.org/x/term` surface) with `libpionrt.a` `+0 B` (`std/term/csrc/term_posix.c` for macOS/Linux/iOS/Android, `std/term/csrc/term_win.c` for Windows — kernel32 + CRT only, MSVC / MinGW-w64 / `arm64_win` — via `[link.<os>] c_sources`, linked only when `term` is imported;
  self-contained, no dependency on `std/os`, so it also links on iOS / Android). `fd` is a standard stream `0` / `1` / `2`;
  any other value is `false` / `None` / `InvalidInput`. Fallible calls return `Result[_, ioerr::IoError]` (the C glue fills `std/ioerr` records): a terminal operation on a stream that is not a terminal / console is `Unsupported` everywhere (POSIX `ENOTTY` from `tcgetattr`, or the explicit check;
  Windows "not a console"), `max_bytes <= 0` is `InvalidInput`, an interrupted `read_password` is `Interrupted` (`code` `EINTR` / `ERROR_OPERATION_ABORTED`;
  the message still names the signal) and its end of input `UnexpectedEof`;
  OS failures carry the mapped `errno` / Win32 kind.
  - `is_terminal(w, fd) -> Bool`: POSIX `isatty`; Windows a console (`_isatty` + `GetConsoleMode`) or an MSYS2 / Cygwin pty pipe (same rule as `std/os` `isatty`).
  - `size(w, fd) -> Option[TermSize]` (`TermSize { cols, rows }`, `#derive(Eq)`): POSIX `ioctl(fd, TIOCGWINSZ)`;
    Windows `GetConsoleScreenBufferInfo` of the visible window (`srWindow`;
    for a console input handle, of `CONOUT$`). `None` when `fd` is not a terminal, reports `0 x 0`, or is an MSYS2 pty (no size query). Size changes are not notified here: POSIX `SIGWINCH` comes from the `std/os` signal subscription.
  - `make_raw(w, fd) -> Result[Unit, IoError]` / `restore(w, fd) -> Result[Unit, IoError]`: raw mode — no echo, no line buffering, no signal keys (Ctrl+C is byte `0x03`), no CR / LF input translation and no output post-processing (`\n` stays `\n`). POSIX: `tcgetattr` / `tcsetattr(TCSANOW)` with the `cfmakeraw` / `golang.org/x/term` `MakeRaw` flags, `VMIN = 1`, `VTIME = 0`. Windows: `fd` must be a console and stdin the console input;
    its mode loses `ENABLE_ECHO_INPUT | ENABLE_LINE_INPUT | ENABLE_PROCESSED_INPUT` and gains `ENABLE_VIRTUAL_TERMINAL_INPUT` (keys arrive as VT sequences). The original mode is saved per terminal, not per `fd`: fd 0 / 1 / 2 usually share one terminal (POSIX: identified by `fstat` `st_rdev`;
    Windows: the one console input), so only the first `make_raw` on a terminal saves its mode, a later one through another fd of the same terminal only records that fd, and `restore` through any recorded fd puts the terminal back once and forgets it (idempotent: `Ok` and a no-op when `fd` is not raw);
    normal process exit (`atexit`) restores every terminal still raw.
    `Err` when `fd` is not a terminal (POSIX `tcgetattr` fails;
    Windows not a console / stdin not the console input) or the OS refuses the mode.
  - `read_input(w, max_bytes, timeout_ms) -> Result[InputChunk, IoError]` (`InputChunk`: `Data(Bytes)` / `Timeout` / `Eof`): raw keyboard bytes from stdin, ready for a VT input decoder (e.g. the `vt100` package), waiting at most `timeout_ms` (`< 0` forever, `0` polls). POSIX: `poll` + `read(0)` (no `read_line` buffer;
    anything `read_line` already buffered is not seen);
    `Eof` on end of input and on `EIO` (the terminal hung up). Windows console: `WaitForSingleObject` on the input handle, records without a character (key-up, focus, mouse, window-size) are consumed and skipped, Ctrl+Space / Ctrl+@ arrive as NUL, text is read with `ReadConsoleW` (32 UTF-16 units at a time;
    a high surrogate ending a read waits for its low half) and returned as UTF-8, and UTF-8 bytes beyond `max_bytes` are kept for the next call (the carry-over holds a whole read, so nothing is dropped;
    its own lock, separate from raw-mode state);
    a pipe is polled with `PeekNamedPipe` (1 ms .. 16 ms backoff), anything else read with `ReadFile`. `Err` for `max_bytes <= 0` or an OS failure.
  - `read_password(w, prompt) -> Result[String, IoError]`: one line from the terminal on stdin with echo off, without its line ending.
    `prompt` (`""` for none) is written to stderr (POSIX `write(2)`;
    Windows `WriteConsoleW` on a console, else `WriteFile` of the UTF-8 bytes) only after echo is off, so keys typed once the prompt is visible are never echoed (Python `getpass`);
    the caller prints the newline after.
    POSIX: `ECHO` off with `ICANON`, `ISIG` and `ICRNL` on (line editing and Ctrl+C keep working);
    Windows: echo, line, processed and VT input off, characters read one at a time with `ReadConsoleW` (UTF-16 → UTF-8) and the line edited by the call itself (Backspace / DEL erase the last character and are the only editing: no cursor keys, no console history or F7 / F8, like `getpass`;
    CR or LF ends the line and a LF right after a CR is consumed with it;
    what follows stays for the next reader) — Python `getpass`'s `msvcrt.getwch` loop.
    Echo comes back on every path: return, `Err`, EOF (Ctrl+D / Ctrl+Z on an empty line is `UnexpectedEof`, message "EOF") and a termination signal;
    a signal that arrives before echo is off ends the call before any prompt is written, and a read that fails mid-line (interrupted, too long, out of memory, read error) also discards the rest of the line (`TCSAFLUSH` / `FlushConsoleInputBuffer`). POSIX: while reading, `SIGINT` / `SIGTERM` / `SIGHUP` / `SIGQUIT` (unless inherited as ignored) are caught by a handler that restores the terminal (`tcsetattr` is async-signal-safe) and wakes the read through a close-on-exec self-pipe;
    the previous handlers are then put back and the signal raised again, so it takes its normal course (default: the process ends, with echo on;
    a `std/os` termination handler: it records it) and the read returns `Interrupted` ("interrupted by signal N");
    the terminal is restored with `TCSAFLUSH`, discarding the half-typed line so a partial password never reaches the next reader.
    Windows: Ctrl+C is read as the character 0x03, in order with the rest of the input, so it ends the read however the key and the read are timed, also in a process started with Ctrl+C ignored (with processed input on, the console aborts only a `ReadConsoleW` already pending and skips that process's handlers, so a Ctrl+C just before the read was lost);
    the call restores the mode, drops pending input (`FlushConsoleInputBuffer`) and returns `Interrupted` ("interrupted by signal 2") **without raising a console control event** (like Python `getpass`'s `KeyboardInterrupt`): unlike POSIX, the Ctrl+C reaches neither the default handler nor a `std/os` handler, and the caller decides what to do (e.g. exit with `os::exit_code_for_signal(2)`). A read aborted by the console (`ERROR_OPERATION_ABORTED`) is the same `Err`;
    a read returning no input otherwise is a read failure, never retried.
    Other console control events (close, logoff, shutdown, a Ctrl+Break or Ctrl+C another process generates) reach a control handler: checking for an event and starting a read is one step under a lock shared with it, and a handler that finds the read started drops pending input and writes one Enter key record (`WriteConsoleInputW`;
    `CancelSynchronousIo` on the reading thread if that fails, which only cancels a read already in the kernel) that ends the read whenever it starts;
    the call flushes the input again once the handler can no longer touch it, so that Enter never reaches the next reader, restores the mode and returns `Interrupted` ("interrupted by signal N") (2 for Ctrl+C / Ctrl+Break, 15 for close / logoff / shutdown);
    the handler passes the event on (`FALSE`) only once the mode is back (at most 2 s), so a default handler ends the process with echo on.
    After close / logoff / shutdown the handler stays registered (a no-op between reads): a `std/os` handler never returns from those events and keeps Windows' handler-list lock, which unregistering would wait for;
    console EOF is Ctrl+Z Enter.
    Errors (`IoError`): `Unsupported` when stdin is not a terminal (no fallback to reading a pipe: a CLI offers `--password-stdin` for that);
    `InvalidData` for a line over 64 KiB (POSIX) / 32 Ki characters (Windows);
    `OutOfMemory` when the line buffer cannot grow;
    `Interrupted` and `UnexpectedEof` as above;
    any other OS failure has its `errno` / Win32 kind (a Windows console read that returns no input without an error code is `Other`). Windows: after a console Close / Logoff / Shutdown event reached a `std/os` termination handler (which then blocks inside the handler call while Windows holds its handler-list lock), `read_password` — which registers and removes a console control handler — blocks forever;
    cleanup after such an event must not call it.
  - `enable_vt_output(w, fd) -> Bool`: output streams only (`fd` `1` / `2`;
    `0` is always `false` — on a Windows input handle the same bit, `0x0004`, is `ENABLE_ECHO_INPUT`). Windows console: sets `ENABLE_VIRTUAL_TERMINAL_PROCESSING` and returns whether it holds (`false` before Windows 10 1511);
    MSYS2 pty `true`. POSIX: `true` exactly when `fd` is a terminal.
  - `color_enabled(is_tty, windows_vt, no_color, clicolor_force, term) -> Bool` (pure, the environment values as `Option[String]`): `NO_COLOR` set and non-empty → `false` (no-color.org;
    it wins over everything);
    else `CLICOLOR_FORCE` set, non-empty and not `"0"` → `true` (even into a pipe);
    else not a terminal → `false`;
    else `TERM == "dumb"` → `false`;
    else `TERM` set and non-empty → `true`;
    else (`TERM` unset or empty) `windows_vt`. On POSIX `windows_vt` is `false`, so a terminal without `TERM` — `cron`, `env -i`, a service — gets no escape sequences (as supports-color and termenv decide);
    a Windows console has no `TERM` at all and gets color when VT output is on for the stream.
    `color_enabled_for(w, fd) -> Bool` applies it to `is_terminal(w, fd)`, `windows_vt = is_windows() && is_terminal && enable_vt_output(w, fd)` (so on Windows it turns VT output on for a console) and this process's `NO_COLOR` / `CLICOLOR_FORCE` / `TERM`.
  - `is_windows() -> Bool` (pure). Wasm32: no `[link.wasm]` glue, as in `std/os`; a Wasm32 program must not call `std/term`.
  - `std/term/e2e/run_e2e.sh <pionc>` (`PION_TERM_E2E_PW_REPEAT=N` repeats the `read_password` session N times as a stress run, default `1`;
    CI uses 40 on a pull request whose branch name contains `std-term`, per `scripts/e2e-stress-env.sh`) runs the e2e app under a PTY (POSIX) / ConPTY (Windows): `size` before and after `pty_resize`,
    raw mode receiving `%`, `}`, `0x03` and CR one byte at a time with no echo, echo back after `restore`,
    `read_password` never showing the password and restoring echo and discarding the half-typed line after Ctrl+C (recorded by a `std/os` handler as `SIGINT` on POSIX,
    also when the driver itself runs with `SIGINT` ignored) and after EOF, Backspace erasing a typo, SIGINT then SIGTERM (POSIX) / a Ctrl+Break then a close console event (Windows) delivered through a test hook between the read's check and its blocking wait still ending the read,
    restoring echo and leaving no input for the next line, `enable_vt_output` / `is_terminal` / `color_enabled_for` under a terminal and over pipes.
    `std/proc/e2e/run_e2e.sh <pionc>` runs the `std/proc` e2e app first on every platform: `exec_replace` (same PID on POSIX;
    `cwd`, environment, stdin / stdout / stderr and exit code pass through), `spawn_detached` (outlives its exited parent — it waits on the parent's PID — writes its redirected `File` / `Append` streams, then `pid_terminate` stops it), byte-exact `Stdio` redirection (binary stdin with NUL / CR LF / Ctrl+Z / `0xFF`, `File` truncation, `Null` swallowing output), `new_process_group`, 200 `child_spawn` children each leading its own process group and `child_terminate_tree` / `child_kill_tree` ending a child by `SIGTERM` / `SIGKILL` with no signal reaching the caller's group (POSIX;
    `PION_PROC_E2E_STRESS=<n>` children instead, CI 2000 on a pull request whose branch name contains `std-proc`), a child whose `setpgid` fails (injected by a test hook) being the `Err` of `child_spawn` / `child_spawn_inherit` with `new_process_group`, reaped and with every pipe closed, PID operations on exited, nonexistent and foreign (init / System) PIDs, and `look_path` (PATH search, PATHEXT preference over an extensionless sibling, relative separators, directories, non-executable files).
- **`std/os`**: process environment for CLIs with `libpionrt.a` `+0 B` (`std/os/csrc/os_posix.c` for macOS/iOS/Linux/Android, `std/os/csrc/os_win.c` for Windows — kernel32 + CRT only, MSVC / MinGW-w64 / `arm64_win` — via `[link.<os>] c_sources`, linked only when `os` is imported;
  the glue includes `std/ioerr/csrc/pion_ioerr.h` and fills `std/ioerr` records). Every API that touches the process takes `World`. Every fallible API returns `Result[_, ioerr::IoError]` (callers branch on `e.kind`;
  `message` is the text for people, also what `#into` gives `?` in a function returning `Result[_, String]`);
  `environ` cannot fail (it panics only when out of memory, like any allocation) and returns the array directly.
  - `is_windows() -> Bool` (pure: compiled for Windows);
    `pid(w) -> Int` (`getpid` / `GetCurrentProcessId`);
    `getuid(w)`, `geteuid(w)` and `getpgrp(w)` return the POSIX real user ID, effective user ID and process group ID as `Int` respectively (all three return -1 on Windows);
    `current_exe(w) -> Result[String, IoError]` (Linux `readlink("/proc/self/exe")` with a growing buffer and a trailing ` (deleted)` removed, so it still answers after the binary was replaced or deleted, macOS `_NSGetExecutablePath` + `realpath`, Windows `GetModuleFileNameW` with a growing buffer up to 64 Ki units, as UTF-8;
    a path that cannot be converted for lack of memory is `OutOfMemory`);
    `cwd(w) -> Result[String, IoError]` (`getcwd` with a growing buffer / `GetCurrentDirectoryW`;
    POSIX: a current directory that was deleted is `NotFound`) and `chdir(w, path) -> Result[Unit, IoError]` (`chdir` / `SetCurrentDirectoryW`;
    `InvalidInput` for an empty path, an embedded NUL or (Windows) invalid UTF-8, without a system call;
    otherwise the OS error's kind: `NotFound`, `NotADirectory`, `PermissionDenied`, ...).
  - `env_set(w, key, value) -> Result[Unit, IoError]` / `env_unset(w, key) -> Result[Unit, IoError]` (`setenv` / `unsetenv`, Windows `SetEnvironmentVariableW`;
    `InvalidInput` when `key` is empty or holds `=` or NUL, or `value` holds NUL (Windows: or either is not valid UTF-8);
    unsetting a missing variable is `Ok`). Changes are seen by `env_get` and inherited by later `std/proc` children (POSIX `environ`, Windows `GetEnvironmentStringsW`);
    like POSIX `setenv` they are not synchronized with concurrent environment reads on other threads.
  - `stdin_read_all_bytes(w) -> Result[Bytes, IoError]`: raw bytes to EOF through the same CRT `stdin` buffer as `read_line` (Windows switches CRT `stdin` to `_O_BINARY` for the rest of the process — later `read_line` calls see raw `\r\n` too, which they already strip — so `\r\n`, NUL and Ctrl+Z (`0x1A`) pass unchanged);
    empty input is `Ok` of empty `Bytes`;
    more than 1 GiB is `FileTooLarge` (message `stdin input exceeds 1073741824 bytes`), a failed read the OS error's kind (Windows: the CRT's `_doserrno` / `errno`), a buffer that cannot grow `OutOfMemory`.
  - `isatty(w, fd) -> Bool` for `fd` `0`/`1`/`2` (any other `fd` is `false`): POSIX `isatty`;
    Windows a console (`_isatty` + `GetConsoleMode` on `_get_osfhandle(fd)`) or an MSYS2/Cygwin pty pipe (`\{msys,cygwin}-*-pty*-*-master`, mintty / Git Bash).
  - Termination: `install_terminate_handler(w) -> Result[Unit, IoError]` (idempotent;
    a failing `sigaction` has its `errno` kind) installs POSIX `sigaction` handlers for `SIGINT`/`SIGTERM`/`SIGHUP` (`SA_RESTART`, all signals masked while it runs;
    a signal the process inherited as `SIG_IGN`, e.g. `SIGHUP` under `nohup`, is left ignored;
    a failing `sigaction` restores the handlers already replaced) and the Windows `SetConsoleCtrlHandler` routine.
    A handler only records the first signal (POSIX `volatile sig_atomic_t`, Windows `InterlockedCompareExchange`) and wakes waiters (POSIX one byte into a non-blocking close-on-exec self-pipe, Windows `SetEvent` on a manual-reset event) — async-signal-safe, no allocation, no Pion code on the signal path.
    Windows maps Ctrl+C / Ctrl+Break to `SIGINT` (`2`) and returns `TRUE`;
    Close / Logoff / Shutdown map to `SIGTERM` (`15`) and the routine then blocks (`Sleep(INFINITE)`), because Windows ends the process as soon as it returns: the main thread keeps running its cleanup until it exits by itself or Windows' own deadline (about 5 s for Close) ends it.
    Windows holds its console-control handler list lock while it calls a handler, so from that moment every later attempt in the process to register or remove a console control handler blocks forever — `term::read_password` and `proc::exec_replace` both do: cleanup after a Close / Logoff / Shutdown event must not call them (`child_terminate_tree`, `child_wait`, file and network I/O are unaffected). `terminated_signal(w) -> Int` returns that first signal or `0`;
    `wait_terminated(w, timeout_ms) -> Int` returns it at once when already received, else blocks (POSIX `poll` on the self-pipe, Windows `WaitForSingleObject`) until one arrives (returns it) or `timeout_ms` passes (returns `0`;
    `< 0` waits forever, `0` polls;
    without an installed handler it sleeps for a positive timeout and returns `0`). `proc::child_wait_event` waits for a child and these signals in one call.
    `exit_code_for_signal(sig)` is `128 + sig` (`proc::ExitStatus::shell_code` uses it for a child a signal ended), and `SIGHUP`/`SIGINT`/`SIGTERM` are `1`/`2`/`15`. `execve` resets these handlers to the default in `std/proc` children.
  - `trim_memory(w) -> Unit`: invokes `pion_rt_trim()` (`libpionrt.a` `+0 B`, no-op on Wasm32 or non-slab runtimes;
    call at phase boundaries outside drop callbacks).
    Trims every slab page even when the calling thread has never allocated a slab object.
    Returns fully free native slab pages (free slots other threads still cache keep theirs until those threads flush) and drains the bounded Linux / macOS large-VM reuse cache (`> 256 KiB`) back to the OS, releases the calling thread's medium-block cache (`<= 256 KiB`) back to the underlying C allocator (`free`, which may keep it resident), and advances the global cross-thread trim epoch so other live threads lazily flush their TLS caches on slow paths or `trim_thread_memory(w)`.
  - `trim_thread_memory(w) -> Unit`: invokes `pion_rt_trim_thread()` (no-op on Wasm32 or non-slab runtimes).
    Call where a resident worker thread goes idle after a burst of allocation: it always puts this thread's free slab slots back on their pages (so the next `trim_memory` unmaps the pages the burst emptied) and empties its medium-block cache.
  - `AllocatorStats` (`slab_mapped_pages`, `slab_chunk_bytes`, `slab_shared_partial_pages`, `slab_shared_remote_lists`, `med_cached_bytes`, `tls_thread_count`, `trim_epoch`, `slab_advised_bytes`, `slab_live_bytes`, `slab_live_objects`, `med_live_bytes`, `large_live_bytes`, `large_cached_bytes`, `trim_pending_threads` : `Int64`) and `allocator_stats(w) -> AllocatorStats`: invokes `pion_rt_allocator_stats` (all 14 slots) to return a point-in-time snapshot of runtime allocator state with zero hot-path overhead (all fields `0` on Wasm32 or non-slab runtimes).
    `slab_advised_bytes` (granules `trim_memory` marked advised and no allocation has reused since, still in `slab_mapped_pages`) is exact at the call;
    `slab_live_objects` / `slab_live_bytes` are as counted by the last `trim_memory` (§4: exact when every other thread flushed its caches before that trim, an upper bound otherwise), which tells a growing live set from sparse pages pinned across many threads.
    `med_live_bytes` (medium blocks allocated and not freed) and `large_live_bytes` (mapped bytes of blocks over 256 KiB allocated and not freed) are exact at the call, and `large_cached_bytes` is the freed large blocks kept for reuse (`0` after `trim_memory`);
    one snapshot is not atomic across fields, except that a block moving between the reuse cache and live use is counted in exactly one of `large_live_bytes` and `large_cached_bytes`;
    both large fields are `0` on Windows and runtimes built with allocator overrides, whose large blocks come from the C allocator.
  - `SlabClassStats` (`class_bytes`, `mapped_pages`, `advised_bytes`, `live_objects`, `live_bytes` : `Int64`) and `allocator_slab_class_stats(w) -> Array[SlabClassStats]`: invokes `pion_rt_allocator_slab_classes` and returns all 18 slab size classes in ascending `class_bytes` (32 to 2048, empty classes included, so successive snapshots line up by index), whose columns sum to the matching `AllocatorStats` fields;
    `[]` on Wasm32 or non-slab runtimes.
  - `ProcessMemory` (`rss_bytes`, `footprint_bytes`, `peak_rss_bytes` : `Int64`, a `val struct`) and `process_memory(w) -> Result[ProcessMemory, IoError]`: macOS / iOS `task_info(TASK_VM_INFO)` (`resident_size`, `phys_footprint`, `resident_size_peak`);
    Linux / Android `/proc/self/status` (`VmRSS`, `RssAnon` — `VmRSS` on kernels before 4.5 without it — and `VmHWM`, parsed in Pion, `Other` without a `VmRSS` line);
    Windows `K32GetProcessMemoryInfo` from kernel32 (`WorkingSetSize`, `PrivateUsage`, `PeakWorkingSetSize`).
    `peak_rss_bytes` is never below `rss_bytes`.
  - `thread_cpu_ns(w) -> Result[Int64, IoError]`: CPU time (user + kernel) of the calling thread in ns, never decreasing on one thread — POSIX `clock_gettime(CLOCK_THREAD_CPUTIME_ID)`, Windows `GetThreadTimes` (100 ns units advanced at scheduler ticks).
  - `CAllocatorTuneResult` (`arena_max_set`, `mmap_threshold_set`, `trim_threshold_set` : `Bool`, a `val struct`), `tune_c_allocator(w, arena_max~ : Int = 0, mmap_threshold~ : Int = 0, trim_threshold~ : Int = 0) -> CAllocatorTuneResult` and `trim_c_allocator(w) -> Bool`: opt-in glibc allocator tuning, nothing changes by default.
    Only on Linux with glibc (`__linux__ && __GLIBC__`) does each `> 0` value go to `mallopt` (`M_ARENA_MAX`, `M_MMAP_THRESHOLD`, `M_TRIM_THRESHOLD`), and only when the environment did not choose it (`MALLOC_ARENA_MAX`, `MALLOC_MMAP_THRESHOLD_`, `MALLOC_TRIM_THRESHOLD_` set and non-empty, or named in `GLIBC_TUNABLES`);
    the environment is never written, so children inherit nothing.
    Called once at startup before other threads start.
    `trim_c_allocator` is glibc `malloc_trim(0) == 1`, meant after `trim_memory` at a phase boundary.
    Elsewhere (macOS, iOS, Windows, musl, Bionic) both do nothing and return `false` fields.
  - Standard streams: `stdout_write(w, data : Bytes)`, `stdout_write_str(w, s : String)`, `stderr_write(w, data : Bytes)`, `stderr_write_str(w, s : String)` → `Result[Unit, IoError]` write every byte, unchanged (NUL, `\r\n`, `0x1A`;
    no newline added;
    `Bytes` / `String` data are passed zero-copy). Each call takes the C stream's lock (`flockfile` / `_lock_file`), `fflush`es the `FILE *` behind the built-in `io_print*` (which flush on every call, `runtime/pion_rt.c` `pion_write_stream`), then writes fd / handle 1 or 2 directly, so output from both stays in call order.
    POSIX: `write` loop (retries `EINTR` and short writes;
    an inherited non-blocking fd is `poll`ed for `POLLOUT`), with `SIGPIPE` blocked in the calling thread (`pthread_sigmask`) for the whole call — the `fflush` of bytes still in the C buffer included — and a `SIGPIPE` the write raised consumed (`sigpending` + `sigwait`), so a closed reader is an `Err` (`BrokenPipe`, message `"write stdout failed: Broken pipe"`) instead of a kill — the process-wide `SIGPIPE` disposition is not changed (built-in `io_print*` still die of it under the default). Windows: a console (`GetConsoleMode` succeeds on `_get_osfhandle(fd)`) gets the UTF-8 as UTF-16 through `WriteConsoleW` (converted 64 KiB of input at a time, cut only between sequences;
    ≤ 8192 units per call, surrogate pairs kept whole;
    invalid UTF-8 becomes U+FFFD;
    an incomplete UTF-8 sequence at the end of a call — up to 3 bytes — is kept per stream and prefixed to that stream's next call);
    any other handle gets the raw bytes through `WriteFile` (a closed pipe fails with `ERROR_NO_DATA` / `ERROR_BROKEN_PIPE`). Errors are `ioerr::IoError`s: `BrokenPipe` when the reader is gone (POSIX `EPIPE`, Windows `ERROR_NO_DATA` / `ERROR_BROKEN_PIPE`;
    `ioerr::is_broken_pipe(e)`), which a CLI piped into `head` usually answers by exiting quietly with `0`;
    otherwise the OS error's kind (`StorageFull`, ...: on Linux stdout on `/dev/full` gives `StorageFull` with code 28, for a direct write and a `BufWriter` flush;
    a failed `fflush` of the C buffer has its `errno` kind on POSIX — `BrokenPipe` for a closed reader — and on Windows the kind of the CRT's `_doserrno` Win32 code, else of its `errno`, else `Other`;
    a Windows stream without an OS handle is `Other` with `ERROR_INVALID_HANDLE`), `code` the raw `errno` / Win32 code and `message` the OS text (`"write stdout failed: Broken pipe"`);
    `stdout_write(...)?` works inside a function returning `Result[_, String]` through `ioerr`'s `#into`. The same errors come from every `BufWriter` write and flush below.
  - `stdin_read(w, max : Int) -> Result[Option[Bytes], IoError]`: `Ok(Some(b))` with `1..min(max, 1 MiB)` bytes (the buffer is capped at 1 MiB, so `max` up to the `Int` maximum allocates no more), `Ok(None)` at end of input, `InvalidInput` for `max <= 0`, a failed read with its OS kind (Windows: a console read aborted by Ctrl+C / Ctrl+Break is `Interrupted`). Under the `stdin` lock it first returns bytes already held in the C `stdin` buffer that `io_read_line` / `stdin_read_all_bytes` fill (glibc `_IO_read_end - _IO_read_ptr`, Apple / BSD `_r`, musl and Android API ≥ 34 `__freadahead`, Windows UCRT `_get_stream_buffer_pointers` / msvcrt `_cnt`;
    on Android below API 34, where the count is not knowable, it takes one byte through `fread` while the buffer may hold data), else does one OS read (`read(0)` retrying `EINTR`;
    Windows `_read` after `_setmode(_O_BINARY)`) and returns what it got without waiting to fill `max`. So the three readers can be mixed in any order without losing or reordering a byte.
    Known limitation: on Windows a console `stdin` is read as the console code page's bytes (as `io_read_line` does), not as UTF-16 through `ReadConsoleW` converted to UTF-8;
    redirected input is raw bytes.
    Windows console reads that Ctrl+C / Ctrl+Break abort (`_read` returns 0 with `ERROR_OPERATION_ABORTED`) are `Err("stdin_read: interrupted …")`, not `Ok(None)`: the console control handler runs on another thread and may not have recorded the event yet when the read returns, so a caller checks `wait_terminated(w, ms)` / `signal_wait(w, ms)` with a positive timeout (both wait on the handler's event, so they see it once it runs;
    `terminated_signal` / a `0` timeout can be too early). POSIX reads are restarted after a caught signal (`SA_RESTART`), so `stdin_read` keeps waiting for input there.
  - `BufWriter` (pure Pion, Rust `BufWriter` / Go `bufio.Writer`): `buf_writer(stream : Stream) -> BufWriter` (`Stream::Stdout` / `Stream::Stderr`, `BUF_WRITER_CAPACITY` = 64 KiB), `buf_writer_with_capacity(stream, cap)` (`cap <= 0` → default), `bw_write(w, bw, data : Bytes)`, `bw_write_str(w, bw, s : String)`, `bw_writeln(w, bw, s : String)` (appends `\n`, never `\r\n`), `bw_flush(w, bw)` → `Result[Unit, IoError]`, `bw_buffered(bw) -> Int`. A write that does not fit flushes first;
    one at least as large as the capacity then goes straight to the stream;
    flushes go through `stdout_write` / `stderr_write`. On a failed flush the buffered bytes are discarded (the OS may already have taken part of them). Nothing is flushed automatically — not at exit, not by `exit` — so a program calls `bw_flush` before it ends.
    1,000,000 `bw_writeln` lines (`"line <i>"`, 11.9 MB) take 182 `write(2)` calls versus 1,000,000 for `io_println`.
  - `exit(w, code : Int) -> Unit` (Go `os.Exit`): `fflush`es the C `stdout` / `stderr` (and on Windows writes U+FFFD for a pending incomplete console UTF-8 sequence), then C `exit(code)` (`atexit` handlers run). It does not flush a `BufWriter` for the caller (`bw_flush` first), and does not wait for threads still running in a `scope`. The return type is `Unit` because the language has no never type: code after the call never runs, but the compiler does not know that, so the enclosing function still needs a final expression of its return type (`os::exit(w, 2)` then `0` in `main`). POSIX keeps the low 8 bits of `code`, Windows all 32.
  - Well-known directories, read from the environment only (Go `os.UserHomeDir` / `UserConfigDir` / `UserCacheDir`, XDG Base Directory;
    no `getpwuid`, no `SHGetKnownFolderPath`, so no shell32 / ole32 import), each `(w) -> Result[String, IoError]`;
    an unset or empty variable is `NotFound`, never a guess: `home_dir` — `$HOME` (Windows `%USERPROFILE%`);
    `config_dir` — Linux / Android `$XDG_CONFIG_HOME` else `$HOME/.config`, macOS / iOS `$HOME/Library/Application Support`, Windows `%AppData%`;
    `cache_dir` — `$XDG_CACHE_HOME` else `$HOME/.cache`, macOS / iOS `$HOME/Library/Caches`, Windows `%LocalAppData%`;
    `data_dir` — `$XDG_DATA_HOME` else `$HOME/.local/share`, macOS / iOS `$HOME/Library/Application Support`, Windows `%AppData%`. Joining drops trailing `/` from `$HOME` first (`HOME=/` gives `/.config`, not `//.config`);
    `home_dir` returns `$HOME` as set.
    A non-empty `$XDG_*_HOME` that is not absolute is `InvalidInput` ("path in $XDG_CONFIG_HOME is relative");
    with neither it is `NotFound` ("neither $XDG_CONFIG_HOME nor $HOME are defined").
  - `user_home_dir(w) -> Result[String, IoError]` prefers non-empty `$HOME` (Windows `%USERPROFILE%`) and falls back to the OS user profile when unset or empty: POSIX `getpwuid_r(getuid(), ...)` (initial size `sysconf(_SC_GETPW_R_SIZE_MAX)` or 16 KiB, doubling on `ERANGE` up to 1 MiB);
    Windows `SHGetKnownFolderPath(FOLDERID_Profile, KF_FLAG_DONT_VERIFY, ...)` + `CoTaskMemFree` resolved once via `InitOnceExecuteOnce` + `LoadLibraryExW(..., LOAD_LIBRARY_SEARCH_SYSTEM32)` / `GetProcAddress` on `shell32.dll` and `ole32.dll` (zero static imports).
    Returns `NotFound` when neither yields a non-empty path;
    `home_dir` keeps its pure environment-variable contract.
  - System information: `os_name() -> String` (pure, compile target: `"linux"` / `"macos"` / `"windows"` / `"ios"` / `"android"`), `arch() -> String` (pure: `"x86_64"` / `"aarch64"` / `"riscv64"`), `os_version(w) -> Result[String, IoError]` (macOS / iOS `sysctlbyname("kern.osproductversion")`, e.g. `"15.2"`, falling back to `uname` release;
    Linux / Android `uname` release, the kernel version;
    Windows `"<major>.<minor>.<build>"` from `RtlGetVersion`, looked up with `GetProcAddress(GetModuleHandleW(L"ntdll.dll"))` so the import table does not grow), `hostname(w) -> Result[String, IoError]` (`gethostname` / `GetComputerNameExW(ComputerNameDnsHostname)`), `cpu_count(w) -> Int` (≥ 1: Linux / Android `sched_getaffinity` + `CPU_COUNT`, falling back to `sysconf(_SC_NPROCESSORS_ONLN)`, which macOS / iOS use;
    Windows the popcount of `GetProcessAffinityMask` with one processor group, else `GetActiveProcessorCount(ALL_PROCESSOR_GROUPS)`;
    on Linux / Android, capped by the tightest readable cgroup v2 `cpu.max` quota, rounded up to a whole CPU, along the process's cgroup and its ancestors under `/sys/fs/cgroup`).
    Arguments and environment reads are the built-ins `world_args` / `env_get`;
    monotonic and wall-clock time are the built-ins `clock_monotonic_us` / `clock_now_ms`.
  - `utc_offset(w, unix_secs : Int64) -> Result[Int, IoError]`: the local time zone's offset from UTC in seconds at that instant, daylight saving included, east positive.
    POSIX `tzset()` + `localtime_r` → `tm_gmtoff` (honours `TZ`, re-read every call);
    Windows `GetDynamicTimeZoneInformation` + `SystemTimeToTzSpecificLocalTimeEx` (the system zone with that year's DST rules;
    `TZ` is ignored). `Err` when the instant does not fit `time_t` (POSIX) or lies outside 1601-01-01T00:00:00Z … 30827-12-30T00:00:00Z (Windows: two days short of the `SYSTEMTIME` end, so every zone's local time still fits;
    `SystemTimeToTzSpecificLocalTime(Ex)` may itself refuse instants near that end with `ERROR_INVALID_PARAMETER`, which is `Err`;
    the local − UTC difference is taken on unsigned 100 ns ticks, which come within 1 s of `INT64_MAX` there, so an accepted instant never yields a wrong offset).
  - Signal subscription (Go `signal.Notify` / `signal.Reset`): `signal_notify(w, sigs : Array[Int]) -> Result[Unit, IoError]` (cumulative;
    stops at the first `Err`, earlier ones stay subscribed), `signal_wait(w, timeout_ms : Int) -> Int` (the next subscribed signal in arrival order, or `0` after `timeout_ms`;
    `< 0` waits forever, `0` polls;
    without any subscription it sleeps a positive timeout and returns `0`;
    `proc::child_wait_event` takes signals from the same queue), `signal_reset(w, sigs) -> Result[Unit, IoError]` (drops a queued arrival and restores the disposition saved when the signal was first hooked, except for signals `install_terminate_handler` also catches, which stay caught;
    a never-subscribed signal is `Ok`). Numbers: `SIGHUP` `1`, `SIGINT` `2`, `SIGQUIT` `3`, `SIGTERM` `15`, and the platform-dependent `sigusr1()` (Linux `10`, Apple `30`), `sigusr2()` (`12` / `31`), `sigwinch()` (`28`);
    on Windows those three return the Linux numbers.
    POSIX accepts exactly `SIGHUP`/`SIGINT`/`SIGQUIT`/`SIGTERM`/`SIGUSR1`/`SIGUSR2`/`SIGWINCH` (any other number — `0`, negative, `SIGKILL`, out of range — is `Unsupported`, as on Windows for everything but `SIGINT` / `SIGTERM`;
    a signal inherited as `SIG_IGN` is caught too, as in Go). One `sigaction` handler (`SA_RESTART`, all signals masked while it runs) serves both this API and the termination API: it records into `volatile sig_atomic_t` slots and, for a subscribed signal not already queued (`__atomic_exchange` on its pending flag), writes an 8-byte packet `{signal, generation}` (one atomic `write` below `PIPE_BUF`) into a non-blocking close-on-exec self-pipe — async-signal-safe, no allocation, no Pion code;
    repeats of a queued signal merge, distinct signals queue in arrival order.
    `signal_wait` `poll`s that pipe and clears the pending mark of the packet it takes.
    `signal_reset` bumps the signal's generation (under the mutex, mod 2^30) and clears its mark, so a packet already in the pipe from before the reset is dropped by `signal_wait` — a reset arrival never comes back after a later `signal_notify`, and a new arrival is delivered exactly once.
    The self-pipe descriptors are published with release stores and read with acquire loads (handler and `signal_wait` take no lock). Windows accepts `SIGINT` (console Ctrl+C / Ctrl+Break) and `SIGTERM` (console Close / Logoff / Shutdown;
    the handler routine then blocks as for termination, Windows ends the process after its own deadline) and returns `Err` for every other number;
    the shared `SetConsoleCtrlHandler` routine queues the event under an SRW lock and sets a manual-reset event, and returns `FALSE` (default handling, process exit) for an event neither API wants.
    `install_terminate_handler` / `terminated_signal` / `wait_terminated` keep their behaviour;
    a signal inherited as ignored stays out of the termination set even when `signal_notify` hooked it.
  - `environ(w) -> Array[(String, String)]` (Go `os.Environ`, Rust `env::vars`): every environment variable as `(name, value)` in the environment's order, reflecting `env_set` / `env_unset`. POSIX: the `environ` array (`_NSGetEnviron()` on Apple) read as `getenv` does, bytes as stored (a value that is not UTF-8 is passed through, like `env_get`). Windows: `GetEnvironmentStringsW` converted strictly to UTF-8;
    an entry that does not convert is skipped (`env_get` gives `None` for it). On every platform, one rule in `parse_environ`: an entry without `=` or with an empty name — every entry starting with `=`, such as Windows' hidden per-drive `=C:=C:\work` or `=FOO=bar` passed through `execve` — is skipped, so no listed name is empty or holds `=`. A name present twice is listed once, with its first value (the one `env_get` returns);
    Windows compares names case-insensitively (ASCII), so `Path` and `PATH` are one name, listed with the stored case.
  - Wasm32: `std/os` has no C glue for `wasm32`;
    target-info APIs (`is_windows() -> false`, `os_name() -> "wasm32"`, `arch() -> "wasm32"`, `cpu_count(w) -> 1`) are compiled in pure Pion via `[targets]` (`target_wasm.pion`) with zero `pion_os_*` host imports, and allocator APIs (`trim_memory`, `trim_thread_memory`, `allocator_stats`, `allocator_slab_class_stats`) use the standard `pion_rt` Wasm host imports.
    Any other `os` function a module calls is a `pion_rt` host import (`pion_os_*`) that the standard host bridges do not provide, so instantiation fails with a `LinkError` unless the embedder supplies it.
    iOS / Android link `os_posix.c` (`[link.ios]` / `[link.android]`).
  - Supervisor contract (a CLI that runs a child while holding a resource, e.g. a lock released over HTTP): `install_terminate_handler`, then `child_spawn_inherit`, then loop on `child_try_wait` + `wait_terminated(w, <poll ms>)` (or, without polling, `proc::start` + `proc::child_wait_event`, see §7 `std/proc`);
    on a signal, give the child a grace period (on POSIX a terminal Ctrl+C or a process-group signal already reached it,
    on Windows the console event did) and `child_terminate_tree` if it is still running, `child_wait` + `child_close`, release the resource,
    and return `exit_code_for_signal(sig)` from `main`. `std/os/e2e/run_e2e.sh <pionc>` exercises it end to end (POSIX `kill(0, SIGTERM)` to the supervisor's own group,
    Windows `GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, 0)` on a private console) together with UTF-8 `argv`/`env_get` from the shell, `env_set`/`env_unset` inheritance,
    the `std/proc` argv quoting round trip, 300 KB binary stdin with NUL / CR LF / Ctrl+Z, `current_exe`, `isatty` over pipes and a PTY / ConPTY, a Unicode `chdir`, `exec_inherit` stdio pass-through,
    1 MiB of binary (NUL / CR LF / Ctrl+Z) through `stdout_write` interleaved with `io_print` and 64 KiB through `stderr_write` compared byte for byte,
    `stdin_read(13)` alternating with `io_read_line` over 6,000 lines compared by digest, `exit(42)` after `io_print` / `stdout_write_str` / a flushed `BufWriter` (an unflushed tail is lost),
    the four directories with their variables set and unset, `SIGUSR1` + `SIGUSR2` sent to the child's own process group arriving in order through `signal_wait`, `SIGWINCH` from `std/proc` `pty_resize`,
    `stdout_write` into a pipe whose reader exited returning `Err` of kind `BrokenPipe` and a 6-line `yes | head -n 1` loop that exits `0` on that kind (POSIX;
    Windows covers it in-process in `os_test.pion`, fd 1 swapped for a pipe whose read end is closed, since MSYS2 pipelines keep a read handle open), `?` on an `IoError` from `stdout_write` / `bw_*` inside a `Result[_, String]` function, a real console Ctrl+Break reaching `signal_notify(SIGINT)` (Windows), and 1,000,000 `bw_writeln` lines intact (under `strace` when available: at most 1,000 `write` calls). `PION_OS_E2E_STRESS=<n>` repeats the timing-dependent cases (process-group USR1/USR2, PTY `SIGWINCH`, Windows Ctrl+Break, both termination/notify install orders with resets, `epipe` / `yes | head -n 1`) `n` times;
    default `1` (each case once);
    CI sets it only on a pull request whose branch name contains `std-os` (150 rounds on POSIX, 50 on Windows;
    `scripts/e2e-stress-env.sh` holds this rule for every std e2e stress loop). Every case that signals its own process group / console first makes and checks a private one (`std/os/e2e/app/csrc/group_{posix,win}.c`): POSIX `setpgid(0, 0)`, then `getpgrp() == getpid()` with the parent outside the group;
    Windows the parent not attached to its console;
    otherwise the case fails with the group state instead of signalling the driver and the shell that runs the script.
- **`std/ioerr`**: the standard library's error type with a kind (Rust `std::io::Error` + `ErrorKind`, Go `errors.Is(err, fs.ErrNotExist)`), pure Pion with no object file of its own (`libpionrt.a` `+0 B`);
  packages whose failures come from the OS return `Result[T, ioerr::IoError]` (`std/fs`, `std/dial`, `std/udp`, `std/term`, `std/rand`, `std/os` and `std/proc` today, and `std/fetch` carries one as `FetchError.cause`;
  `std/net`, `std/http` and `std/tls` keep `Result[T, String]` until they are migrated one by one;
  a migration that would break callers keeps a `Result[_, String]` wrapper for one release, except `std/proc`, which moved in one step together with its second generation).
  - `pub struct IoError { pub kind : ErrorKind, pub code : Int, pub message : String }` (`#derive(Eq)`, like `ErrorKind`, so `e.kind == ErrorKind::NotFound` and `Result[_, IoError]` comparisons work;
    comparing two whole `IoError`s compares `code` and `message` too, so branch on a kind with `e.kind == ErrorKind::X` or `is_kind`, never by building an `IoError` to compare against): `kind` is what callers branch on;
    `code` is the raw OS error number — POSIX `errno`, Windows `GetLastError()` / `WSAGetLastError()` (a `DWORD` above `2^31 - 1` wraps to a negative `Int`) — or `0` when the error did not come from the OS (argument checks, closed handles);
    `message` is the complete human-readable text (context, OS text, paths).
  - `pub enum ErrorKind`, the declaration order being the numeric code (`kind_code(k) -> Int`, `kind_from_code(n) -> ErrorKind` with anything outside `0 ..< KIND_COUNT` (`34`) giving `Other`), with the snake_case `kind_name(k) -> String` for `--json` output.
    Codes and names are stable from the release that first ships `std/ioerr`: from then on kinds are only appended, never renumbered or renamed.
    Sources (POSIX `errno` constants a libc lacks are not mapped;
    every other value, and `0`, is `Other`):
    - `0 Other` (`other`): unmapped, e.g. `EBADF`, `EIO`, `ERROR_INVALID_HANDLE`, `ERROR_GEN_FAILURE`, `EAI_FAIL` / `WSANO_RECOVERY` (11003).
    - `1 NotFound` (`not_found`): `ENOENT`, `ESRCH` (no such process);
      `ERROR_FILE_NOT_FOUND` (2), `ERROR_PATH_NOT_FOUND` (3), `ERROR_INVALID_DRIVE` (15), `ERROR_BAD_NETPATH` (53), `ERROR_BAD_NET_NAME` (67). Never a host name that does not resolve (`HostNotFound`).
    - `2 PermissionDenied` (`permission_denied`): `EACCES`, `EPERM`; `ERROR_ACCESS_DENIED` (5), `ERROR_PRIVILEGE_NOT_HELD` (1314), `WSAEACCES` (10013).
    - `3 AlreadyExists` (`already_exists`): `EEXIST`; `ERROR_FILE_EXISTS` (80), `ERROR_ALREADY_EXISTS` (183).
    - `4 NotADirectory` (`not_a_directory`): `ENOTDIR`; `ERROR_DIRECTORY` (267).
    - `5 IsADirectory` (`is_a_directory`): `EISDIR`; no Windows code (packages set it where Windows answers otherwise, see `std/fs`).
    - `6 DirectoryNotEmpty` (`directory_not_empty`): `ENOTEMPTY`; `ERROR_DIR_NOT_EMPTY` (145).
    - `7 InvalidInput` (`invalid_input`): `EINVAL`;
      `ERROR_INVALID_PARAMETER` (87), `ERROR_NEGATIVE_SEEK` (131), `ERROR_NO_UNICODE_TRANSLATION` (1113), `WSAEINVAL` (10022), `WSATYPE_NOT_FOUND` (10109);
      `EAI_SERVICE`, `EAI_BADFLAGS` (Windows: 10109, 10022).
    - `8 InvalidData` (`invalid_data`): raised by packages for malformed data (e.g. `std/fs` `read_line` past `max_line`), and a file that is not an executable format: `ENOEXEC`;
      `ERROR_BAD_FORMAT` (11), `ERROR_INVALID_EXE_SIGNATURE` (191), `ERROR_BAD_EXE_FORMAT` (193), `ERROR_EXE_MACHINE_TYPE_MISMATCH` (216).
    - `9 TimedOut` (`timed_out`): `ETIMEDOUT`; `ERROR_SEM_TIMEOUT` (121), `WAIT_TIMEOUT` (258), `ERROR_TIMEOUT` (1460), `WSAETIMEDOUT` (10060).
    - `10 Interrupted` (`interrupted`): `EINTR`; `ERROR_OPERATION_ABORTED` (995), `WSAEINTR` (10004).
    - `11 BrokenPipe` (`broken_pipe`): `EPIPE`, `ESHUTDOWN`; `ERROR_BROKEN_PIPE` (109), `ERROR_NO_DATA` (232), `WSAESHUTDOWN` (10058).
    - `12 WouldBlock` (`would_block`): `EAGAIN`, `EWOULDBLOCK`; `WSAEWOULDBLOCK` (10035).
    - `13 UnexpectedEof` (`unexpected_eof`): `ERROR_HANDLE_EOF` (38); no `errno`.
    - `14 StorageFull` (`storage_full`): `ENOSPC`, `EDQUOT`; `ERROR_HANDLE_DISK_FULL` (39), `ERROR_DISK_FULL` (112), `ERROR_DISK_QUOTA_EXCEEDED` (1295).
    - `15 ReadOnlyFilesystem` (`read_only_filesystem`): `EROFS`; `ERROR_WRITE_PROTECT` (19).
    - `16 CrossesDevices` (`crosses_devices`): `EXDEV`; `ERROR_NOT_SAME_DEVICE` (17).
    - `17 FilesystemLoop` (`filesystem_loop`): following symbolic links (Windows: reparse points) ran into a loop — `ELOOP`; `ERROR_CANT_RESOLVE_FILENAME` (1921).
    - `18 TooManyLinks` (`too_many_links`): the hard-link limit — `EMLINK`; `ERROR_TOO_MANY_LINKS` (1142).
    - `19 ResourceBusy` (`resource_busy`): `EBUSY`, `ETXTBSY`; `ERROR_SHARING_VIOLATION` (32), `ERROR_LOCK_VIOLATION` (33), `ERROR_BUSY_DRIVE` (142), `ERROR_BUSY` (170), `ERROR_PIPE_BUSY` (231).
    - `20 Unsupported` (`unsupported`): `ENOSYS`, `ENOTSUP`, `EOPNOTSUPP`;
      `ERROR_INVALID_FUNCTION` (1), `ERROR_NOT_SUPPORTED` (50), `ERROR_CALL_NOT_IMPLEMENTED` (120), `WSAEOPNOTSUPP` (10045);
      `EAFNOSUPPORT`, `EPROTONOSUPPORT`, `ESOCKTNOSUPPORT`, `ENOTTY` (a terminal operation on something that is not a terminal), `WSAEPROTONOSUPPORT` (10043), `WSAESOCKTNOSUPPORT` (10044), `WSAEAFNOSUPPORT` (10047);
      `EAI_FAMILY`, `EAI_SOCKTYPE` (on Windows these are 10047 and 10044).
    - `21 InvalidFilename` (`invalid_filename`): `ENAMETOOLONG`, `EILSEQ` (a name the filesystem cannot store, e.g. non-UTF-8 on APFS);
      `ERROR_INVALID_NAME` (123), `ERROR_BAD_PATHNAME` (161), `ERROR_FILENAME_EXCED_RANGE` (206).
    - `22 FileTooLarge` (`file_too_large`): `EFBIG`; `ERROR_FILE_TOO_LARGE` (223).
    - `23 OutOfMemory` (`out_of_memory`): `ENOMEM`, `EAI_MEMORY`; `ERROR_NOT_ENOUGH_MEMORY` (8), `ERROR_OUTOFMEMORY` (14).
    - `24 ConnectionRefused` (`connection_refused`): `ECONNREFUSED`; `ERROR_CONNECTION_REFUSED` (1225), `WSAECONNREFUSED` (10061).
    - `25 ConnectionReset` (`connection_reset`): `ECONNRESET`; `ERROR_NETNAME_DELETED` (64), `WSAECONNRESET` (10054).
    - `26 ConnectionAborted` (`connection_aborted`): `ECONNABORTED`; `ERROR_CONNECTION_ABORTED` (1236), `WSAECONNABORTED` (10053).
    - `27 NotConnected` (`not_connected`): `ENOTCONN`; `ERROR_PIPE_NOT_CONNECTED` (233), `WSAENOTCONN` (10057).
    - `28 AddrInUse` (`addr_in_use`): `EADDRINUSE`; `WSAEADDRINUSE` (10048).
    - `29 AddrNotAvailable` (`addr_not_available`): `EADDRNOTAVAIL`; `WSAEADDRNOTAVAIL` (10049).
    - `30 NetworkUnreachable` (`network_unreachable`): `ENETUNREACH`, `ENETDOWN`; `ERROR_NETWORK_UNREACHABLE` (1231), `WSAENETDOWN` (10050), `WSAENETUNREACH` (10051).
    - `31 HostUnreachable` (`host_unreachable`): `EHOSTUNREACH`; `ERROR_HOST_UNREACHABLE` (1232), `WSAEHOSTUNREACH` (10065).
    - `32 HostNotFound` (`host_not_found`): a host name that does not resolve — `EAI_NONAME`, `EAI_NODATA`, `EAI_ADDRFAMILY` (where defined); `WSAHOST_NOT_FOUND` (11001), `WSANO_DATA` (11004).
    - `33 HostLookupTemporary` (`host_lookup_temporary`): the resolver could not answer now (`EAI_AGAIN`;
      `WSATRY_AGAIN` (11002)) — retry later.
      Deliberately not `TimedOut`, which callers read as "the deadline they set elapsed" (`EAI_AGAIN` also covers a server failure, `SERVFAIL`), and not `HostNotFound` (an answer that the name does not exist must not be retried);
      this is Go's `DNSError.IsTemporary` without `IsTimeout`, while Rust leaves every resolver error uncategorized.
  - Conversions: `#into IoError::to_string(self) -> String` returns `message`, so a function returning `Result[_, String]` applies postfix `?` to a `Result[_, IoError]` directly (single-hop `#into`, §3.4). There is deliberately no `String -> IoError` conversion (it would silently classify every text error as `Other`): `new(kind, message)` (code `0`), `with_code(kind, code, message)` and `other(message)` build one explicitly;
    `with_context(e, suffix)` appends to the message keeping kind and code.
  - Predicates: `is_kind(e, k)`, `is_not_found`, `is_already_exists`, `is_permission_denied`, `is_broken_pipe`, `is_not_a_directory`, `is_a_directory`, `is_directory_not_empty`, `is_would_block`, `is_interrupted`, `is_timed_out`, `is_filesystem_loop`, `is_host_not_found`, `is_unsupported` (all `(e : IoError) -> Bool`).
  - C side: the mapping is done in C (the numbers differ per platform) by the header-only `std/ioerr/csrc/pion_ioerr.h` (`static inline` only, so `std/ioerr` compiles to no object): `pion_ioerr_kind_from_errno(int)`, `pion_ioerr_kind_from_win32(uint32_t)` (numeric literals, no `<windows.h>`, so the Windows table compiles and is unit-tested on every host), `pion_ioerr_kind_from_gai(int gai, int sys_errno)` (`getaddrinfo` results, which are not `errno` values: `EAI_SYSTEM` defers to `sys_errno`;
    on Windows the `EAI_*` codes are WSA codes and go through the Windows table;
    POSIX includes `<netdb.h>`), `PION_IOERR_*` kind numbers, `pion_ioerr_tag(rec, cap, kind, code)` (returns the message area) and `pion_ioerr_set(rec, cap, kind, code, msg)`. A package's glue includes it through `[link] cc_flags = ["-I../ioerr/csrc"]` (relative `-I` resolves against the package directory, which holds for the in-repo `std/` tree and an installed `share/pion/std/` alike) and depends on `ioerr = { path = "../ioerr" }`. Error record (`record_new() -> Ptr`, `RECORD_CAP` = `528` bytes, read without consuming by `record_read(rec) -> IoError`, read and freed by `record_take(rec) -> IoError`, or freed by `record_free(rec)`): int64 kind at `0`, int64 code at `8`, NUL-terminated UTF-8 message at `16` (at most 511 bytes, cut by `snprintf`);
    a zeroed record reads as `Other` / `0` / `"unknown error"`.
  - Wasm32: pure Pion, compiles and runs; packages using records keep their own Wasm32 behaviour.
  - Drift check: `sh scripts/check-ioerr-spec.sh` (run by `verify-all.sh` and `test-linux.sh`) extracts every name `pion_ioerr.h` maps (`#ifdef E...` guards and the `case N: /* NAME */` comments) and fails unless each appears in this entry.
  - Tests (`std/ioerr/ioerr_test.pion`, test-only `csrc/ioerr_test_entries.c` via `[link.test]`): every mapped `errno` constant and `EAI_*` code (looked up by name on the running platform;
    one the libc lacks prints a `std/ioerr test: ... SKIPPED` line) and every mapped Windows code gives its kind (`EAI_SYSTEM` defers to `errno`), unmapped values give `Other`;
    codes and names round-trip and are unique;
    records round-trip and truncate;
    `?` converts once into `String` and keeps `IoError` otherwise.
- **`std/fs`**: filesystem APIs for CLIs beyond the `World` built-ins, with `libpionrt.a` `+0 B` (`std/fs/csrc/fs_posix.c` for macOS / iOS / Linux / Android, `std/fs/csrc/fs_win.c` for Windows — kernel32 + CRT only, MSVC / MinGW-w64 / `arm64_win` — via `[link.<os>] c_sources`, linked only when `fs` is imported;
  test-only fixtures in `csrc/fs_test_*.c` via `[link.test.<os>]`). Every API that touches the filesystem takes `World` first and fails with `Result[_, ioerr::IoError]` (`std/ioerr`): `kind` is the `ErrorKind` mapped from `errno` / `GetLastError()` (or set by `fs` itself, see *Error kinds* below), `code` the raw OS number (`0` for errors `fs` raises itself) and `message` the text people see — the OS text (`<context>: <strerror>` / `<context> (winerr=N): <FormatMessageW>`) and, where one is involved, the path;
  a caller returning `Result[_, String]` applies postfix `?` directly (the `#into` conversion yields `message`). The C glue includes `std/ioerr/csrc/pion_ioerr.h` (`[link] cc_flags = ["-I../ioerr/csrc"]`) and fills an `ioerr` error record per call.
  Error messages describe the failing step and the path(s), not the API name, because several entry points share an implementation (`write_atomic` / `atomic_create` / `move_path`, `copy_all` / `move_path`, `remove_all` / `move_path`). Paths are UTF-8 `String`s: an empty path or an embedded NUL is `Err` before any syscall;
  Windows converts strictly (invalid UTF-8 is `Err`) to UTF-16 and gives paths of 248+ UTF-16 units the `\\?\` / `\\?\UNC\` prefix (after `GetFullPathNameW`), so they work past `MAX_PATH` without a long-path manifest.
  Descriptors are `O_CLOEXEC`;
  Windows handles are not inheritable and are opened with `FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE` (an open file can be renamed or deleted, as on POSIX). APIs that act on a name itself rather than following it — `open_read_nofollow`, `open` with `nofollow`, `lstat`, `remove_file`, `remove_dir`, `remove_all`, `rename` / `rename_exchange` / `rename_noreplace` / `move_path` (both paths), `read_link`, `copy_all` (both paths) and the `link` of `symlink` — first drop trailing separators (`/`;
  on Windows also `\`), keeping roots — one definition, `root_len` in `fs.pion`, shared by every name check and by `create_dir_all`'s walk up: POSIX `/` (leading separators count as one);
  Windows `X:` / `X:\`, `\\?\X:` / `\\?\X:\` (and `\\.\`), `\\server\share[\]`, `\\?\UNC\server\share[\]`, or a lone leading separator (table-tested in "root_len / is_root_path / parent_path / entry_path share one root definition"), because a trailing separator makes the OS resolve a final symlink and act on its target;
  `\` is an ordinary filename character on POSIX.
  Other paths are passed as given: `copy_file`'s `dst` follows a final symlink like `cp` (a `dst/` naming a directory is `Err`), and a trailing separator on `create_temp*`'s `dir` is harmless;
  `create_dir_all` drops trailing separators;
  `set_permissions`, `read_file` and `write_file` take a trailing separator as naming a directory on every platform (`NotADirectory` when a non-directory is there;
  `write_file` of a missing `new/` is `IsADirectory` when its parent exists — Linux `open(O_CREAT)` says so, macOS `ENOENT`, Windows `ERROR_INVALID_NAME`;
  the same for all three here — and `NotFound` when the parent is missing too), and `write_atomic` / `atomic_create` refuse it (`InvalidInput`). Option structs (`OpenOptions`, `WalkOptions`) have immutable fields, so they are `Send`: build them from their constructor with struct update syntax, e.g. `fs::OpenOptions::{ ..fs::open_options(), write: true, create: true }` or `fs::WalkOptions::{ ..fs::walk_options(), follow_symlinks: true }` (assigning a field is `cannot assign to immutable field`). On Wasm32, as with `std/os`, the package compiles but its glue symbols stay unresolved `extern "C"` imports that the stock `pion_wasm_rt*.mjs` hosts do not provide.
  - Built-ins and `std/fs`: the `World` built-ins `fs_mkdir_p`, `fs_rename`, `fs_chmod`, `fs_readlink`, `fs_read_bytes` / `fs_write_bytes` and `fs_write_atomic_bytes` do the jobs of `create_dir_all`, `rename`, `set_permissions`, `read_link`, `read_file` / `write_file` and `write_atomic` below but report failure as `Bool` or `Result[_, String]`, which loses what went wrong: use the `std/fs` functions whenever a caller branches on the error (e.g. falling back to a copy only on `CrossesDevices`, as `move_path` does). They also differ where noted below: `read_link` returns a Windows link's stored target (the built-in returns the fully resolved final path);
    `write_atomic` keeps the target's permission bits and flushes the directory.
    Built-ins with no `std/fs` counterpart stay as they are: `fs_exists`, `fs_is_dir`, `fs_size`, `fs_mtime_ms` (`try_exists` / `stat` when errors matter), `fs_read` / `fs_write` (`String` whole files), `fs_append` (one-shot append), `fs_list_dir` (bare sorted names);
    `fs_symlink` is superseded by `symlink` below, since it always fails on Windows.
    Whether a directory is writable is answered by creating and removing a probe (`create_temp(w, dir, ".probe-*")` + `close` + `remove_file`), not `access(2)`, which is wrong under ACLs, read-only mounts and Windows attributes;
    a regular file's executability is `stat(...).is_exec`.
  - Types: `FileKind` (`File` / `Dir` / `Symlink` / `Other`;
    Windows symlinks and junctions are `Symlink`, devices and pipes `Other`);
    `Metadata { kind, size : Int64, mode : Int, mtime_ms : Int64, readonly : Bool, is_exec : Bool, dev : Int64, ino : Int64, nlink : Int64, uid : Int, raw_mode : Int, mtime_nsec : Int, ctime_ms : Int64, ctime_nsec : Int, atime_ms : Int64, atime_nsec : Int, reparse_tag : Int, is_dir_entry : Bool }` — `mode` is the POSIX permission bits `& 0o7777` (Windows synthesizes `0o444` read-only / `0o666`, `| 0o111` for directories), `readonly` is "no write bit at all" (POSIX) / `FILE_ATTRIBUTE_READONLY`, `is_exec` is a regular file with any execute bit (POSIX) / a `.exe` `.com` `.bat` `.cmd` name, case-insensitive (Windows), `dev` / `ino` are `st_dev` / `st_ino` (Windows volume serial number / file index;
    `0` when only directory data was readable, e.g. `pagefile.sys`, or the handle is a character device or pipe);
    `nlink` is the hard link count `st_nlink` (Windows `nNumberOfLinks`;
    `0` in the same Windows cases as `dev` / `ino`);
    `uid` and `raw_mode` are POSIX owner ID and full mode including file type, or `-1` and `0` on Windows.
    Modification, status change and access times pair Unix epoch milliseconds rounded down (saturating on POSIX) with nanoseconds within the second (`0..=999999999`, Windows resolution 100 ns).
    For example, 100 ns before the epoch gives `-1` ms and `999999900` ns.
    Windows uses `FileBasicInfo.ChangeTime` for status changes, with zero for both fields when unavailable.
    Windows fails metadata lookup if a reparse tag cannot be queried on the handle. It reports the signed 32-bit `reparse_tag` (zero for non-reparse entries and on POSIX).
    Pure `is_name_surrogate(m : Metadata) -> Bool` tests bit `0x20000000` of the tag.
    `is_dir_entry` tests `FILE_ATTRIBUTE_DIRECTORY`, including directory symlinks and junctions that `lstat` reports as `Symlink`. On POSIX it means `kind == Dir`.
    `OpenOptions { read, write, append, truncate, create, create_new : Bool, mode : Int, nofollow, nonblock : Bool }` with `open_options()` = read-only, `mode = MODE_FILE` (customize with `OpenOptions::{ ..open_options(), write: true }`);
    `File { path : String }` (opaque handle, copies share it);
    `ReadChunk` (`Data(Bytes)` / `Eof`);
    `Whence` (`Start` / `Current` / `End`);
    `DirEntry { name, kind }`;
    `WalkOptions { follow_symlinks : Bool, max_depth : Int }`, `WalkEntry { path, name, kind, depth }` (plus private cached metadata, see `entry_metadata`), `Walker`;
    `AtomicFile { file : File, temp_path : String, target : String }` (plus private state);
    `LineReader`, `Line` (`Text(String)` / `Eof`). Constants `MODE_FILE = 0o666`, `MODE_DIR = 0o777` (both under the umask), `CHUNK = 65536`;
    `is_windows() -> Bool` and `join(dir, name) -> String` (platform separator, no doubled separator) are pure.
  - Handles: `open(w, path, opts) -> Result[File, IoError]` (POSIX `open` with `O_RDONLY`/`O_WRONLY`/`O_RDWR`, `O_APPEND`, `O_TRUNC`, `O_CREAT`, `O_CREAT | O_EXCL` for `create_new`, `mode & 0o7777` under the umask;
    Windows `CreateFileW` with `GENERIC_READ`/`GENERIC_WRITE` or, for `append`, `FILE_GENERIC_WRITE & ~FILE_WRITE_DATA` so every write lands at the end, `CREATE_NEW` / `CREATE_ALWAYS` / `OPEN_ALWAYS` / `TRUNCATE_EXISTING` / `OPEN_EXISTING` as in Rust, `FILE_FLAG_BACKUP_SEMANTICS`, and `FILE_ATTRIBUTE_READONLY` when a created file's `mode` lacks `0o200`;
    a named pipe — `\\.\pipe\<name>`, `\\?\pipe\<name>`, `\\<server>\pipe\<name>`, `\\?\UNC\<server>\pipe\<name>` or `\\.\UNC\<server>\pipe\<name>` — is opened with `SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION`, so the server can identify the client but never act as it, and nothing else is, because the same bit means `FILE_FLAG_OPEN_NO_RECALL` for a file (both `0x100000` in the Windows headers);
    handles are binary — no newline translation). `Err` before any syscall when none of `read`/`write`/`append` is set, when `truncate`/`create`/`create_new` lack `write`/`append`, or for `truncate` with `append`. `create_new` fails when anything — a dangling symlink included — exists at the path.
    `nofollow` and `nonblock` default to false. POSIX maps them independently to `O_NOFOLLOW` and `O_NONBLOCK`.
    Windows ignores `nonblock`. With `nofollow` it opens the final entry with `FILE_FLAG_OPEN_REPARSE_POINT` and checks the handle before truncating.
    For non-surrogate reparse points Windows reopens without `FILE_FLAG_OPEN_REPARSE_POINT` for normal data access.
    Before truncation or use, the volume serial number and file index must match the first handle or the open fails with `FilesystemLoop`.
    Final links (on Windows, name surrogates only) give `FilesystemLoop`, except that exclusive creation still reports an existing entry. Parent links are followed.
    Shorthands: `open_read(w, path)`, `create(w, path)` (write + create + truncate, Go `os.Create`), `create_new(w, path)` (write + `create_new`, Rust `File::create_new`), `open_append(w, path)` (append + create;
    logs).
    `open_read_nofollow(w, path : String) -> Result[File, IoError]` opens an existing entry read-only, refusing a symlink in the final component with `FilesystemLoop`.
    It follows links in parent components.
    POSIX uses `O_NOFOLLOW | O_NONBLOCK` so a FIFO opens without waiting for a writer.
    Windows opens with `FILE_FLAG_OPEN_REPARSE_POINT`, rejects every reparse point (including junctions) with `FilesystemLoop` and fails if it cannot query `FileAttributeTagInfo` on the handle.
    A directory (`Dir`) or POSIX FIFO (`Other`) can succeed.
    To require a regular file with specific permissions, check `kind` and `mode` with `file_metadata(w, f)` and read from that same handle, even if the name changes.
    `read(w, f, max_bytes) -> Result[ReadChunk, IoError]` reads straight into the returned `Bytes` (a short read is cut with one copy) and returns `Data` with `1..max_bytes` bytes or `Eof` (repeatable;
    a pipe whose writer closed — Windows `ERROR_BROKEN_PIPE` / `ERROR_HANDLE_EOF` — is `Eof`);
    `max_bytes <= 0` is `Err`;
    POSIX retries `EINTR`.
    `read_into(w, f, buf : Bytes, off, max_bytes) -> Result[Int, IoError]` reads into `buf[off .. off + max_bytes)` with no allocation and returns the count (`0` at end of file and for `max_bytes == 0` on an open file;
    a closed file is `InvalidInput` even then);
    `off < 0`, `max_bytes < 0` or `off + max_bytes > buf.length()` is `InvalidInput` before any read, and a read-only `fs_mmap_ro` buffer traps (`cannot mutate read-only mmap Bytes`) like every write to it.
    `read_at(w, f, offset : Int64, buf : Bytes)` / `write_at(w, f, offset : Int64, data : Bytes)` return `Result[Int, IoError]` for one transfer at an absolute byte offset, preserving the cursor (POSIX `pread` / `pwrite` retrying `EINTR`, Windows synchronous `ReadFile` / `WriteFile` with `OVERLAPPED` and cursor restoration).
    Short transfers are allowed.
    Empty buffers and reads at EOF return zero.
    A negative offset, closed file or positioned write on an append handle gives `InvalidInput`.
    The read destination must be writable as for `read_into`.
    `write_all(w, f, data : Bytes)` / `write_str(w, f, s)` write everything (short writes looped, `EINTR` retried, a write that makes no progress is `Err`). `seek(w, f, offset : Int64, whence) -> Result[Int64, IoError]` (`lseek` with 64-bit `off_t` / `SetFilePointerEx`;
    past-EOF seeks allowed, a resulting negative offset is `Err`) and `tell(w, f)`. `set_len(w, f, size : Int64)` (`ftruncate` / `SetFileInformationByHandle(FileEndOfFileInfo)`;
    offset unchanged;
    negative size `Err`). `sync(w, f)` (`fsync` / `FlushFileBuffers`). `file_metadata(w, f) -> Result[Metadata, IoError]` (`fstat` / `GetFileInformationByHandle`). `close(w, f) -> Result[Unit, IoError]` is idempotent across copies (`is_closed(f) -> Bool`);
    every other call on a closed `File` is `Err`. POSIX `close` is never retried after `EINTR` (the descriptor is already released);
    Windows first drops this handle's lock (`UnlockFileEx`) because the OS may release the locks of a closed handle lazily.
  - `sync_full(w, f) -> Result[Unit, IoError]` requests a device-cache flush with `fcntl(F_FULLFSYNC)` on macOS and iOS.
    On `ENOTSUP`, `EINVAL`, `ENODEV` or `ENOTTY` it falls back to `fsync`; other errors are propagated.
    Other POSIX platforms use `fsync` and Windows uses `FlushFileBuffers`, as in `sync`.
    POSIX calls retry `EINTR`, and a closed file returns `InvalidInput`.
  - `file_set_permissions(w, f : File, mode : Int) -> Result[Unit, IoError]` sets `mode & 0o7777` with POSIX `fchmod` on the handle.
    Windows leaves attributes unchanged.
    Both return `InvalidInput` for a closed handle.
  - `sync_dir(w, path : String) -> Result[Unit, IoError]` follows links and returns `NotFound` for a missing directory or `NotADirectory` for a file.
    POSIX opens the directory read-only, calls `fsync` and closes it, propagating errors including unsupported directory sync.
    Windows checks that the directory exists and returns success without flushing.
  - `open_dir(w, path : String) -> Result[Dir, IoError]` opens an existing directory.
    Prefix links are allowed, but a final link (including a Windows junction) is `FilesystemLoop` even with trailing separators.
    A regular file is `NotADirectory`.
    `open_subdir(w, d, name)` opens a child under the same final-link rule.
    `Dir` is opaque and explicitly closed like `File`.
    `dir_close(w, d)` is idempotent across copies, and all other operations on a closed directory return `InvalidInput`.
    Already opened children remain usable.
    POSIX resolves names relative to the descriptor even across renames.
    Windows retains directory handles up the opened chain without delete sharing and uses resolved extended paths.
    Non-surrogate reparse directories are reopened with the filter active and checked for the same volume and file index.
  - All child names (including both names of two-directory operations) must be single components.
    Empty names, `.`, `..`, NUL, slash, backslash and on Windows also colon are `InvalidInput`.
    `dir_open_file(w, d, name, opts)` takes the same `OpenOptions` as `open` and returns a `File` whose `path` is the component.
    With `nofollow`, Windows checks the opened entry's direct parent before truncation.
    `dir_metadata(w, d)` inspects the directory handle itself.
    `dir_metadata_at(w, d, name)` follows a final link and `dir_symlink_metadata_at(w, d, name)` examines the link itself.
    Following links (including the default file open) can reach outside the directory.
    `dir_read_dir(w, d)` returns `Array[DirEntry]` in filesystem order like `read_dir_unsorted`, starting afresh on every call.
    `dir_read_dir_meta(w, d) -> Result[Array[DirMetaEntry], IoError]` has the same order and restart behavior and rejects a closed handle with `InvalidInput`.
    Each `DirMetaEntry` has public fields `name : String`, `kind : FileKind` (without following links) and `mode : Int`.
    POSIX reads kind and the low 12 mode bits together with `fstatat(AT_SYMLINK_NOFOLLOW)`, skipping entries that disappeared (`ENOENT`) and reporting other errors.
    Windows uses the enumeration attributes and reparse tag (name surrogates count as links), with mode zero.
    A listing is not an atomic snapshot.
  - `dir_create_dir(w, d, name, mode : Int64)` creates a new directory.
    `dir_set_permissions(w, d, mode : Int64)` acts on the directory itself.
    Both use the low 12 bits on POSIX (creation subject to umask) and ignore mode on Windows.
    `dir_sync(w, d)` has the platform behavior of `sync_dir` on the open directory.
    `dir_remove_file(w, d, name)` removes a file or link, including directory symlinks and Windows junctions, without following the target.
    `dir_remove_dir(w, d, name)` removes an empty directory, refusing links.
    `dir_utimes_now(w, d, name)` sets access and modification times to now without following the entry.
  - `dir_rename(w, src_dir, src_name, dst_dir, dst_name)`, `dir_rename_noreplace` and `dir_hard_link` act on entries between two open directories without following the source link.
    The first permits replacement, the second requires the single-step no-replace guarantee of `rename_noreplace` below (`Unsupported` where unavailable), and the third creates a new hard link.
    Windows renames and removes through verified source handles and never falls back to a path-based move.
    Mutations and close return `Result[Unit, IoError]`.
  - `line_reader(f, max_line) -> LineReader` / `read_line(w, r) -> Result[Line, IoError]`: pure-Pion buffered line splitting (Go `bufio.Scanner` + `ScanLines`) from the handle's current offset, reading `CHUNK`-sized blocks, so memory stays at `max_line` plus one chunk whatever the file size;
    the buffer doubles while a long line accumulates (linear copying), capped at `max_line + 2 + CHUNK`. Lines come without `\n` or `\r\n`;
    a final line without a terminator is returned, then `Eof` (repeatable;
    an empty file is `Eof` at once). A line longer than `max_line` bytes (terminator excluded;
    `max_line <= 0` means 1 MiB) is `Err` and the reader stays failed.
    Lines decode as UTF-8 (`Bytes::to_string`).
    `line_scanner(f, max_line) -> LineScanner` / `scan_line(w, s) -> Bool` is the same scan with no allocation per line (Go `bufio.Scanner.Scan`;
    a type of its own, so `read_line` programs are unchanged): `true` with the line at `line_buf(s)[line_start(s) .. line_end(s)]` (same terminators and `max_line` limit, not decoded), `false` at end of file or on an error, which `line_err(s) -> Option[IoError]` returns (the scanner then stays failed);
    the line is valid only until the next `scan_line`.
  - Metadata: `stat(w, path)` follows symbolic links (POSIX `stat`;
    Windows `CreateFileW(FILE_READ_ATTRIBUTES, FILE_FLAG_BACKUP_SEMANTICS)` + `GetFileInformationByHandle`, falling back to `FindFirstFileW` data only on `ERROR_SHARING_VIOLATION`, for files the OS keeps open exclusively, and never for a reparse point when following;
    every other error, a symlink loop included, is `Err`);
    `lstat(w, path)` describes the link itself (`lstat`;
    Windows adds `FILE_FLAG_OPEN_REPARSE_POINT` and reports `Symlink` for `IO_REPARSE_TAG_SYMLINK` / `IO_REPARSE_TAG_MOUNT_POINT`;
    other reparse points, e.g. cloud placeholders, report their file / directory kind). A missing path is `Err`;
    directories report `size = 0` on Windows.
  - Directories: `create_dir(w, path) -> Result[Bool, IoError]` creates one level (`mkdir(path, MODE_DIR)` / `CreateDirectoryW`): `Ok(true)` created by this call, `Ok(false)` something — directory, file or link — already exists there (`EEXIST` / `ERROR_ALREADY_EXISTS`;
    the `pion_fs_mkdir_excl_status` contract), `Err` otherwise (missing parent, permission, ...).
    `create_dir_mode(w, path, mode : Int) -> Result[Bool, IoError]` validates `mode` in `0..=0o7777` (else `InvalidInput`) and creates one directory with that mode in a single `mkdir(path, mode)` call (Windows validates `mode` and calls `CreateDirectoryW`): `Ok(true)` created, `Ok(false)` a directory already exists there, `AlreadyExists` when a non-directory occupies `path`.
    `remove_dir(w, path)` removes an empty directory (`rmdir`;
    Windows opens the entry with `FILE_FLAG_OPEN_REPARSE_POINT` and deletes it through the handle, read-only included). `remove_file(w, path)` removes a file or a symlink, never its target (`unlink`;
    Windows deletes through a handle with `FileDispositionInfoEx` `DELETE | POSIX_SEMANTICS | IGNORE_READONLY_ATTRIBUTE` — the name goes away at once even while others hold the file open — falling back on older systems to clearing `FILE_ATTRIBUTE_READONLY` and `FileDispositionInfo`;
    directory symlinks and junctions are removed too);
    a real directory is `Err`. `remove_all(w, path)` is `rm -rf`: `Ok` when `path` does not exist, removes a file or link at `path` without following it, and otherwise empties and removes the directory.
    POSIX: `lstat`, then `open(O_DIRECTORY | O_NOFOLLOW)` and, for each entry, `unlinkat` or `openat(dirfd, name, O_DIRECTORY | O_NOFOLLOW)` + recursion + `unlinkat(AT_REMOVEDIR)`, all relative to the parent's descriptor — a directory swapped for a symlink mid-walk makes `openat` fail with `ELOOP` / `ENOTDIR` and the link itself is unlinked (Rust's CVE-2022-21658 fix), so nothing outside the tree is touched;
    entries vanishing concurrently are ignored;
    because deleting while `readdir` iterates may make a filesystem skip entries, a directory is rewound and scanned again after every pass, until a pass sees no entry (Go's `RemoveAll` likewise reopens it);
    one descriptor and one C frame are held per level, and nesting deeper than 4096 levels is `Err` (in practice the descriptor limit comes first: with `RLIMIT_NOFILE` = 256, the macOS default, `openat` fails with `EMFILE` at roughly 250 levels — an `Err` of kind `Other`, `code` = `EMFILE`, with every descriptor closed;
    `std/fs/e2e` step 13);
    errors name the entry they happened on.
    Windows (kernel32 has no handle-relative open): each entry is opened itself (`FILE_FLAG_OPEN_REPARSE_POINT`, `DELETE` access, no `FILE_SHARE_DELETE`) and checked through the handle;
    a real directory stays held — so it cannot be renamed or replaced by a link — while `FindFirstFileExW` enumerates and removes its children, and every entry, read-only ones and links included, is deleted through its handle as in `remove_file`;
    a directory is enumerated again after every pass that deleted something with POSIX semantics, until a pass finds nothing (a pass that needed the classic disposition stops rescanning, since those names stay listed until closed);
    nesting deeper than 4096 levels is `Err`. After trailing separators are dropped, a `path` whose last component is `.` or `..` (so `dir/./` and `sub/../` too), or that is a filesystem root, is `Err` before anything is touched.
    `read_dir(w, path) -> Result[Array[DirEntry], IoError]` lists entries other than `.` / `..` sorted byte-wise by UTF-8 name (deterministic across platforms), each with its kind without following links (`readdir` `d_type`, `fstatat(AT_SYMLINK_NOFOLLOW)` when `DT_UNKNOWN`;
    Windows `FindFirstFileExW(FindExInfoBasic)` attributes + reparse tag);
    a file or missing path is `Err`.
  - Walking (Go `filepath.WalkDir`): `walker(w, root, opts) -> Walker`, `walk_next(w, wk) -> Result[Option[WalkEntry], IoError]`, `walk_skip_dir(wk)` and `walk(w, root, opts) -> Result[Array[WalkEntry], IoError]` (all entries, stopping at the first `Err`);
    `walk_options()` = no link following, `max_depth = -1` (unlimited;
    `0` = root only). Pre-order, the root first (`lstat`ed like every other entry, so a dangling-link root is a `Symlink` entry even when following;
    `depth = 0`, `name` its last component, or the root itself for `/` / `X:\`), each directory's entries in `read_dir` order, `path = join(parent, name)`. `walk_skip_dir` right after a directory entry prunes its subtree.
    The walker holds only the listings along the current path (never the whole tree). An unlistable directory is returned once as `Err` and the walk continues with its next sibling;
    a missing root is `Err`. With `follow_symlinks`, a link is reported with its target's kind (a dangling one stays `Symlink`) and a directory reached through one is entered unless its `(dev, ino)` is already on the current path — such a loop is reported but not entered;
    without it, links are reported as `Symlink` and never entered.
    `entry_metadata(w, e) -> Result[Metadata, IoError]` (Go `fs.DirEntry.Info`, Rust walkdir `DirEntry::metadata`) is the `Metadata` of what `kind` describes — the link target when the walk followed a link, else the entry itself.
    What it saves and what it does not: listing never `stat`s an entry (`readdir` `d_type`;
    Windows `FindFirstFileExW` data, which is not used for metadata because it lacks the file id and a link target's attributes), so without `follow_symlinks` every entry except the root still costs one `lstat` when its metadata is wanted — the system call a caller would make itself, now made on demand and never twice;
    it is free (no system call), on every platform, only for what the walk already `stat`ed: the root (always) and, with `follow_symlinks`, every directory and every link (each `stat`ed to resolve it), while regular files and other entries still cost one `lstat`. A walk that never asks makes one listing per directory and nothing more.
    An entry removed after it was listed is `NotFound`.
  - `copy_file_exclusive(w, src, dst) -> Result[Int64, IoError]` copies a regular file to a new name and returns the byte count.
    Trailing separators are stripped from both names.
    A final source link (Windows name surrogate) is refused and an occupied destination returns `AlreadyExists`.
    Creation is exclusive (POSIX `O_CREAT | O_EXCL | O_NOFOLLOW`, Windows `CopyFileW` with fail-if-exists), but readers may see a partial copy.
    POSIX restores the low nine permission bits after copying and removes the new file on failure.
    Windows copies attributes and timestamps and removes the new file if the final size query fails.
  - `copy_file(w, src, dst) -> Result[Int64, IoError]` copies a regular file's bytes and permission bits to `dst` (created or truncated) and returns the bytes copied: macOS `fclonefileat` (APFS copy-on-write, only when `dst` does not exist yet) else `open(O_TRUNC)` + `fchmod` + `fcopyfile(COPYFILE_DATA)` (on `ENOTSUP` / `EINVAL` both files are rewound and `dst` truncated before the read/write loop;
    any other `fcopyfile` failure is `Err`);
    Linux `copy_file_range` (falling back to a read/write loop on `EXDEV` / `ENOSYS` / `EINVAL` / `EOPNOTSUPP` / `EPERM`, and when the first call copies 0 bytes — procfs / sysfs files report size 0 yet have content);
    Windows `CopyFileW` (attributes incl. read-only and timestamps too). `Err` when `src` is not a regular file or `src` and `dst` are the same file (same `dev`/`ino`, volume serial/file index).
  - `create_dir_all(w, path) -> Result[Unit, IoError]` (Go `os.MkdirAll`, Rust `fs::create_dir_all`): pure Pion over `stat` / `create_dir`. It `stat`s upward (following links) to the deepest existing ancestor, then creates each missing level downward with `MODE_DIR` under the umask.
    `Ok` when `path` already is a directory or a symlink to one (the filesystem root included);
    an existing non-directory at `path` or on the way is `NotADirectory`;
    a dangling symlink in the way is `AlreadyExists` (its target is not created). When a `create_dir` finds the name taken (`Ok(false)`) the entry is `stat`ed again and a directory counts as created, so processes creating overlapping trees concurrently all succeed (`std/fs/e2e`: two processes racing over one 30×30 tree). Components are not normalized by `std/fs`: POSIX resolves `x/../y` on disk (creating `x`, then `y`), while Windows folds `..` lexically (`GetFullPathNameW`), creating only `y`.
  - `set_permissions(w, path, mode : Int) -> Result[Unit, IoError]` (Go `os.Chmod`, Rust `fs::set_permissions`) follows a final symlink, as `chmod(2)` does (there is no portable way to change a link's own mode). `mode` outside `0..=0o7777` is `InvalidInput`. POSIX: `chmod(path, mode)` (the kernel may drop bits it does not allow, e.g. setgid for a non-member). Windows keeps only the read-only attribute (`CreateFileW(FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES)` on the target + `SetFileInformationByHandle(FileBasicInfo)`, timestamps untouched):

    | POSIX bits in `mode` | Windows result | `stat(...).mode` afterwards |
    |---|---|---|
    | owner write `0o200` set (e.g. `0o644`, `0o600`, `0o755`, `0o200`) | `FILE_ATTRIBUTE_READONLY` cleared | `0o666` (`0o777` for a directory) |
    | owner write `0o200` clear (e.g. `0o444`, `0o555`, `0o400`, `0`) | `FILE_ATTRIBUTE_READONLY` set | `0o444` (`0o555` for a directory) |
    | every other bit: group / other, execute, setuid / setgid / sticky | ignored | — |

    Making a file executable (`0o755`) is therefore a no-op on Windows beyond clearing read-only: executability there comes from the name (`stat(...).is_exec`). A read-only directory attribute does not stop Windows from creating or deleting entries in it.
  - `set_times(w, path, atime_ms : Int64, mtime_ms : Int64) -> Result[Unit, IoError]` sets access and modification timestamps in Unix epoch milliseconds (aligned with `Metadata.mtime_ms`;
    negative timestamps before 1970 use floor division so `tv_nsec` stays in `0..999_999_999`), following a final symlink: POSIX `utimensat(AT_FDCWD, path, ts, 0)`;
    Windows `CreateFileW(FILE_WRITE_ATTRIBUTES, FILE_FLAG_BACKUP_SEMANTICS)` + `SetFileTime` (works for both files and directories;
    timestamps `<= -11644473600000` or past the `FILETIME` upper bound return `InvalidInput`).
    A trailing separator requires a directory (`NotADirectory` otherwise).
  - `set_times_nofollow(w, path, atime_ms, mtime_ms) -> Result[Unit, IoError]` uses the same epoch milliseconds and range checks as `set_times` but strips trailing separators and updates the entry itself, even a dangling link (`AT_SYMLINK_NOFOLLOW` or `FILE_FLAG_OPEN_REPARSE_POINT`).
    `file_set_times(w, f, atime_ms, mtime_ms) -> Result[Unit, IoError]` updates the open file with `futimens` or `SetFileTime` (Windows requires `FILE_WRITE_ATTRIBUTES`).
    Unrepresentable timestamps return `InvalidInput` (on POSIX the seconds must fit `time_t`; filesystems may further limit precision or range).
  - `set_times_ns(w, path, atime_sec : Int64, atime_nsec : Int, mtime_sec : Int64, mtime_nsec : Int) -> Result[Unit, IoError]` follows the final link.
    `set_times_nofollow_ns(w, path, atime_sec, atime_nsec, mtime_sec, mtime_nsec)` updates the entry itself after stripping trailing separators.
    `file_set_times_ns(w, f, atime_sec, atime_nsec, mtime_sec, mtime_nsec)` updates an open file with the same result type.
    Each timestamp is a floor Unix second plus a fraction in `0..999_999_999` nanoseconds, including before 1970.
    Invalid fractions or unrepresentable times return `InvalidInput`.
    POSIX passes nanoseconds directly, subject to filesystem precision.
    Windows rounds down to 100 ns and requires the resulting FILETIME tick count in `1..2^63-1`.
  - `reflink(w, src, dst) -> Result[Unit, IoError]` requests a copy-on-write clone, stripping trailing separators and not following either final link.
    Apple `clonefile` with `CLONE_NOFOLLOW` can clone regular files, links and directory trees;
    Linux accepts regular files only (`FilesystemLoop` for links, `Unsupported` for directories, `InvalidInput` for other opened types).
    `dir_reflink_file(w, src, dst_dir, dst_name) -> Result[Unit, IoError]` clones an open regular file into one valid child component of an open directory (`fclonefileat` on Apple, `FICLONE` on Linux).
    Both create exclusively (`AlreadyExists` for an occupied destination);
    Linux restores the source's low nine permission bits and removes the new entry on failure, but creation and cloning are not atomic there.
    `file_reflink(w, dst, src) -> Result[Unit, IoError]` issues Linux `FICLONE` between open files; use a fresh writable destination as this does not truncate a longer destination or copy metadata.
    None of these operations falls back to copying bytes: unavailable cloning returns `Unsupported` (including Windows), and a reported `EXDEV` maps to `CrossesDevices`.
  - `file_has_extra_metadata(w, f) -> Result[Bool, IoError]` checks special mode bits and visible extended attributes on Linux and Apple, plus BSD flags on Apple and extended ACL entries on macOS (not iOS).
    Unsupported attribute lists count as empty; other platforms return `Unsupported`.
    These handle operations reject closed handles with `InvalidInput` before platform dispatch.
  - `disk_free(w, path) -> Result[DiskSpace, IoError]` returns `DiskSpace { available_bytes : Int64, free_bytes : Int64, total_bytes : Int64 }` for the filesystem containing `path` (saturated at `Int64::max_value()`): macOS / iOS `statfs` (64-bit block counts);
    other POSIX `statvfs` (`unit = f_frsize ? f_frsize : f_bsize`, clamping negative / wrapped `f_bavail` to `0`);
    Windows `GetDiskFreeSpaceExW` (resolving regular files, cross-volume symlinks and UNC roots via `GetFinalPathNameByHandleW` + `GetVolumePathNameW`).
    A trailing separator on a non-directory returns `NotADirectory`.
  - `read_link(w, path) -> Result[String, IoError]` (Go `os.Readlink`, Rust `fs::read_link`) returns a symlink's target exactly as stored (one hop, not resolved;
    relative targets stay relative), acting on the link itself (trailing separators dropped). Not a link (a file, a directory) is `InvalidInput` (POSIX `EINVAL`;
    Windows `ERROR_NOT_A_REPARSE_POINT`, reclassified). POSIX `readlink` with a growing buffer (up to 1 MiB). Windows opens the entry with `FILE_FLAG_OPEN_REPARSE_POINT` and reads it with `FSCTL_GET_REPARSE_POINT`: symlinks (`IO_REPARSE_TAG_SYMLINK`) and directory junctions (`IO_REPARSE_TAG_MOUNT_POINT`) both answer, as in Go: a relative symlink's substitute name as stored, an absolute one or a junction without the NT prefix (`\??\C:\x` → `C:\x`, `\??\UNC\host\share` → `\\host\share`);
    other reparse tags are `InvalidInput`.
  - Whole files — text is `fs::read_to_string(w, p)?` (validated) and `fs::write_file(w, p, s.to_bytes())`. `read_file(w, path) -> Result[Bytes, IoError]` (Go `os.ReadFile`, Rust `fs::read`) opens the path (following links), takes the size from `fstat` only as a first guess and reads until end of file: a file that grows while it is read is read to its end at that moment (when the buffer fills, one more 64 KiB read probes for more before it is enlarged, so a file read at exactly its size comes back without a copy), and FIFOs, pipes, character devices and `/proc` files (size 0) are read until EOF — a FIFO first waits for a writer, then reads until the writer closes.
    A directory is `IsADirectory`;
    more than 2,147,483,631 bytes (`PION_MAX_CONTAINER_LEN`, the `Bytes` limit) is `FileTooLarge` (checked against the size guess before allocating, and again while growing). `Bytes::to_string` (`pion_bytes_to_str`) copies the bytes verbatim — no UTF-8 validation and no replacement character — so invalid UTF-8 in the file stays in the `String` as it was.
    `read_to_string(w, path) -> Result[String, IoError]` (Rust `fs::read_to_string`) is `read_file` plus strict UTF-8 validation (RFC 3629: shortest forms only, no surrogates U+D800..U+DFFF, nothing past U+10FFFF, no sequence cut at the end): anything else is `InvalidData` with the byte offset in the message;
    a leading byte-order mark is kept, as in Rust and Go.
    There is no string counterpart of `write_file` (`s.to_bytes()`). `write_file(w, path, data : Bytes) -> Result[Unit, IoError]` (Go `os.WriteFile`, Rust `fs::write`) creates (`MODE_FILE` under the umask) or truncates, writes everything and closes;
    it is neither atomic nor synced (a failure midway leaves a partial file: use `write_atomic`). Both are pure Pion over `open` / `read` / `write_all` / `close`.
  - Atomic replacement (Rust `tempfile::NamedTempFile::persist`, Go `renameio.PendingFile.CloseAtomicallyReplace`): `atomic_create(w, path) -> Result[AtomicFile, IoError]` creates a temporary beside the target named `.<name>.tmp-<16 lowercase hex digits>` (`.pion-tmp-<16 hex>` when `<name>` is longer than 232 bytes), exclusively (`O_CREAT | O_EXCL | O_NOFOLLOW`;
    Windows `CREATE_NEW`, `GENERIC_READ | GENERIC_WRITE | DELETE`, shared `FILE_SHARE_READ | FILE_SHARE_DELETE` only — after the commit that handle is the target until it is closed, and a concurrent writer's rename over it or a reader's open must not hit a sharing violation;
    the e2e runs two writers and a reader at once), mode `0o600` while written when a regular file is at `path` (else `0o666` under the umask);
    POSIX keeps the target's directory open for the final rename and flush.
    `af.file` is an ordinary `File` open for reading and writing at offset 0 (`write_all`, `write_str`, `seek`, ... — but not `close`);
    the target is untouched until `atomic_commit(w, af) -> Result[Unit, IoError]`, which gives the temporary the existing target's permission bits (`& 0o7777`;
    Windows: its read-only attribute;
    a new file keeps what it was created with;
    the owner is never carried over), flushes it (`fsync`;
    Apple `F_FULLFSYNC`, falling back to `fsync` where unsupported;
    Windows `FlushFileBuffers`), closes it and renames it over the target — POSIX `renameat` within the open directory, then `fsync` of the directory (skipped only where the filesystem cannot sync directories: `EINVAL` / `ENOTSUP`) so the rename itself survives a crash;
    Windows renames the open handle (`SetFileInformationByHandle(FileRenameInfoEx)` with `REPLACE_IF_EXISTS | POSIX_SEMANTICS | IGNORE_READONLY_ATTRIBUTE`, so a read-only target, or one others hold open with delete sharing, is still replaced;
    before Windows 10 1607, or on filesystems without it, the handle is closed and `MoveFileExW(MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)` is used;
    NTFS journals the rename, there is no directory flush). After a crash or power loss at any point the target holds the old content or the complete new one.
    A symlink at the target is replaced itself, not written through;
    a directory there is `IsADirectory` (checked at create;
    a rename that fails because one appeared since is reported so too). `atomic_abort(w, af)` closes and removes the temporary (deleted through its handle on Windows) and leaves the target alone.
    Every failure before the rename — writing, flushing, setting the bits, the rename itself — removes the temporary (Windows clears the read-only attribute it may already have set);
    if that removal fails too, the error keeps the first failure's kind and its message names the temporary left behind;
    if only the final directory flush fails, the new content is in place and the `Err` says so.
    `atomic_abort` is idempotent and `Ok` after a commit (so it can run on every exit path);
    a second `atomic_commit`, one after `atomic_abort`, or one after the caller closed `af.file` is `InvalidInput` (and removes the temporary). An `AtomicFile` dropped without commit or abort — or a process that dies before either — leaves its temporary behind.
    `is_atomic_temp(name) -> Bool` (pure) tells whether a file name (a last component, as `read_dir` gives it) is such a temporary;
    generation and recognition share one definition in `fs.pion` (`atomic_temp_name`, round-trip tested). There is deliberately no function that deletes them: another process may be writing that very file, and only the caller can tell it is abandoned (older than any write could take, or no writer can exist because the caller holds the lock all its writers take);
    the doc comment of `is_atomic_temp` gives the recommended start-up cleanup (filter `read_dir` with `is_atomic_temp`, remove those older than a bound, under the program's own lock). `write_atomic(w, path, data : Bytes) -> Result[Unit, IoError]` (Go `google/renameio`, Rust `tempfile::persist`) is exactly `atomic_create` + one `write_all` + `atomic_commit` (`atomic_abort` when the write fails). The final rename is `rename`'s handle rename on the temporary's own handle (so nothing can swap the temporary between its last write and the rename), with the same replace semantics.
  - `copy_all(w, src, dst) -> Result[Unit, IoError]` (Go 1.23 `os.CopyFS`, `cp -pPR`) copies `src` — a directory with everything below it, or a single file or symlink — to `dst`, which names the copy itself (never "into" an existing directory). As `CopyFS`: an existing directory at `dst` or below it is merged into;
    any other existing entry is never overwritten (`AlreadyExists`, the existing content untouched;
    a non-directory or a link where a directory goes is `NotADirectory` — links below `dst` are not followed). Permission bits are kept (`& 0o7777`, as `copy_file`;
    Windows: the read-only attribute of files and directories);
    a directory is created `0o700`, filled, and only then given its final mode, so read-only source directories copy;
    a directory that already existed keeps its mode.
    Owners, extended attributes and hard links (each becomes its own file) are not kept, nor timestamps except where the platform's copy keeps them (Windows `CopyFileExW`). Symbolic links are recreated with the same target and never followed — in `src` or below `dst` — even if the tree changes while it is copied: POSIX opens each directory once and handles every entry relative to it (`fstatat(AT_SYMLINK_NOFOLLOW)`;
    `openat(O_NOFOLLOW | O_NONBLOCK)` for files, `O_NONBLOCK` cleared once `fstat` confirms a regular file, so a FIFO swapped in cannot block;
    `O_DIRECTORY | O_NOFOLLOW` for directories;
    `readlinkat` / `symlinkat`, `mkdirat`, files created `O_CREAT | O_EXCL | O_NOFOLLOW`);
    an entry replaced between its classification and its opening is classified again (a directory swapped for a link is copied as that link), and one that vanished is skipped (`fs_test.pion` "copy_all: entries changed during the copy never lead out of src" swaps a directory and a file for links out of the tree and deletes a file at exactly that point through the test-only hook `pion_fs_std_copy_hook`, which programs never set). Entries are copied in byte-wise UTF-8 name order on every platform (as `read_dir`;
    Windows collects a directory's names before copying them), so what is already copied when an entry fails is the same everywhere.
    Each file is created `O_CREAT | O_EXCL | O_NOFOLLOW` and filled through `copy_file`'s data path (`fcopyfile`, Linux `copy_file_range`, read/write) — never with APFS `fclonefileat`, which follows a symlink at the destination name, even a dangling one, and creates the file where it points;
    a partially written file is removed when its copy fails.
    Windows holds each source directory open without `FILE_SHARE_DELETE` (it cannot be renamed or replaced meanwhile) and opens every entry itself (`FILE_FLAG_OPEN_REPARSE_POINT`): symlinks are recreated with `CreateSymbolicLinkW` (directory flag from the source link;
    unprivileged creation requested — without Developer Mode or the privilege that fails as the OS says), directory junctions as junctions (a new empty directory given the same reparse data with `FSCTL_SET_REPARSE_POINT`;
    no privilege needed), files with `CopyFileExW(COPY_FILE_FAIL_IF_EXISTS | COPY_FILE_COPY_SYMLINK)` after checking that nothing — a dangling link included, which `FAIL_IF_EXISTS` would write through — is at the destination name (a file swapped for a link is copied as the link);
    other reparse points are copied as their file or directory.
    FIFOs, sockets and devices are `InvalidInput` (Go's `ErrInvalid`). `dst` naming the same entry as `src` is `InvalidInput` before anything is created, decided by file identity (`lstat` `(dev, ino)` / volume serial + file index of both names, links not followed — so `copy_all(ln, ./ln)` is refused while `copy_all(f, link_to_f)` is `AlreadyExists`);
    a directory `src` with `dst` inside it is `InvalidInput` too (the canonical `src` against `dst`'s canonical parent plus its last name, so a final link at `dst`, even a dangling one, is not resolved;
    compared with `/` → `\` and ASCII case folded on Windows), and again while copying (a source directory with the destination root's identity);
    The top-level entry is copied by the same code as every entry below it — POSIX classifies it with `fstatat`, opens the source before creating anything (an unreadable source leaves nothing behind) and never follows a link at `dst`. Nesting deeper than 4096 levels is `FilesystemLoop` (as `remove_all`), but on POSIX the descriptor limit comes first: `copy_all` holds two descriptors per level of nesting (the source and destination directories;
    `remove_all` holds one), so with `RLIMIT_NOFILE` = 256 (the macOS default) a copy fails at roughly 120 levels and a removal at roughly 250. Reaching the limit is an `Err` of kind `Other` with `code` = `EMFILE` (24 on Linux and macOS) naming the entry, never a crash;
    every descriptor of the failed call is closed, and what was copied stays as described below (`std/fs/e2e` step 13 runs both on a 100-level tree under `ulimit -n 64` and then opens 40 files). Windows holds one handle per level and has no such per-process limit in practice.
    A link at `dst` itself is not followed either: a directory onto it (dangling or not) is `NotADirectory`, a file onto it `AlreadyExists`;
    `dst` as a filesystem root is `InvalidInput`. On error what was already copied stays — the caller can `remove_all(dst)` — and directories not finished stay at `0o700`, so that removal works even when the source directories were read-only.
  - `move_path(w, from, to) -> Result[Unit, IoError]` (Python `shutil.move`, `mv`): `rename` first;
    only when that is `CrossesDevices` it copies instead — a regular file into an `atomic_create` temporary beside `to` (bytes via `copy_file`'s data path, the source's permission bits, flushed to the device) committed over `to`;
    anything else (a tree, a symlink) with `copy_all` into a temporary beside `to` named like `atomic_create`'s (so `is_atomic_temp` recognizes it), then `rename`d over `to` — and `from` is removed (`remove_all`) only after `to` is in place.
    `to` names the result and follows `rename`'s rules (an existing file is replaced;
    a directory replaces only an empty directory;
    never "into" a directory). On one filesystem the move is one atomic rename.
    Across filesystems it is not atomic, but `to` holds the old entry or the complete new one at every moment;
    a failure before `to` is in place removes the temporary and leaves `from` and `to` untouched;
    a failure removing `from` afterwards leaves `to` complete and the rest of `from` in place (the `Err` says so). The temporary (a file: `atomic_abort`;
    a tree: one shared cleanup, `discard_impl`) and the moved source are removed like `remove_all`, except that read-only directories in them are first given owner `rwx` (POSIX;
    walking without following links), so a read-only tree moves across filesystems as `rename` moves it within one (a read-only top directory is renamed into place with owner write added — moving a directory to another parent rewrites its `..`, which POSIX `rename` refuses without it — and gets its mode right after);
    if a cleanup itself fails, the returned error keeps the first failure's kind and its message adds what was left behind ("move_path: every failing step leaves no temporary and the source as it was" injects a failure at each step: missing destination directory, unreadable source file, a FIFO in the tree, the final rename onto a non-empty directory of a read-only tree, and a successful read-only move). A moved tree is not flushed to the device before `from` is removed (as `mv`);
    a moved file is.
  - `try_exists(w, path) -> Result[Bool, IoError]` (Rust `Path::try_exists`) follows symbolic links like `stat`: `Ok(true)` when it succeeds, `Ok(false)` only for `NotFound` (a dangling link included);
    every other failure — `PermissionDenied` below an unreadable directory, `FilesystemLoop`, `NotADirectory` for a path through a file, `InvalidInput` — is `Err`, never a guessed `false`.
  - Temporary files: `temp_dir(w) -> String` (`$TMPDIR` without trailing `/`, else `/tmp`, Android `/data/local/tmp`;
    Windows `GetTempPath2W` resolved at run time, else `GetTempPathW`, trailing `\` removed;
    not checked for existence). `create_temp(w, dir, pattern) -> Result[File, IoError]` (Go `os.CreateTemp`): `dir == ""` means `temp_dir`, the last `*` of `pattern` is replaced by a random decimal string (appended when there is none;
    a separator in `pattern` is `Err`), and the file is created read-write with `create_new` and mode `0o600`, retrying on collisions;
    the path is `f.path`. `create_temp_dir(w, dir, pattern) -> Result[String, IoError]` likewise creates a `0o700` directory.
    Randomness comes from the OS (`arc4random_buf`;
    Linux / Android `getrandom`, else `/dev/urandom`;
    Windows CRT `rand_s`) without other std packages;
    exclusive creation guarantees uniqueness regardless.
    The caller removes what it created.
  - `canonicalize(w, path) -> Result[String, IoError]` is `pion_fs_canon_path` (`runtime/pion_cli.c`) verbatim: `realpath` when the path exists;
    otherwise the longest existing prefix is resolved (symlinks followed, at most 32 hops) and the missing tail appended with `.` / `..` folded;
    `ELOOP` is `Err`. Windows `GetFullPathNameW` + `GetFinalPathNameByHandleW(FILE_NAME_NORMALIZED)` on the longest existing prefix, `\\?\` / `\\?\UNC\` removed;
    a dangling reparse point is `Err`.
  - `canonicalize_existing(w, path) -> Result[String, IoError]` resolves the whole path, following links, without appending a missing suffix.
    A missing target or dangling link returns `NotFound`, an empty path or embedded NUL returns `InvalidInput`.
    POSIX uses `realpath`; Windows opens the existing target and gets its normalized path from that handle with the same prefix removal as `canonicalize`.
    No separate existence check is needed. A later use of the returned name can still observe changes to the filesystem.
  - `rename(w, from, to) -> Result[Unit, IoError]` (Go `os.Rename`, Rust `fs::rename`): POSIX `rename(2)`;
    Windows, as Rust's `fs::rename`, opens the entry itself (`DELETE`, `FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS`, sharing everything) and renames the handle with `SetFileInformationByHandle(FileRenameInfoEx)`, flags `REPLACE_IF_EXISTS | POSIX_SEMANTICS | IGNORE_READONLY_ATTRIBUTE`, so — as on POSIX — a read-only target and a target other handles hold open with delete sharing are replaced (those handles keep the old file);
    where that class is missing or refused (`ERROR_INVALID_PARAMETER` / `ERROR_NOT_SUPPORTED` / `ERROR_INVALID_FUNCTION`: before Windows 10 1607, FAT) it falls back to `MoveFileExW(MOVEFILE_REPLACE_EXISTING)`, which refuses a read-only or open target (`PermissionDenied`). Neither ever copies (no `MOVEFILE_COPY_ALLOWED`);
    `write_atomic`'s commit uses the same handle rename.
    An existing file at `to` is replaced atomically (the write-a-temporary-file-then-rename pattern). It acts on the names (trailing separators dropped, a final symlink renamed rather than followed) and never copies: another filesystem / volume is `CrossesDevices` (`EXDEV` / `ERROR_NOT_SAME_DEVICE`). A file onto a directory is `IsADirectory`, a directory onto a file `NotADirectory`, onto a non-empty directory `DirectoryNotEmpty`;
    a directory onto an empty directory replaces it (Windows too, through `FileRenameInfoEx`;
    only the `MoveFileExW` fallback refuses: `AlreadyExists`);
    a directory into its own subtree is `InvalidInput` (POSIX `EINVAL`;
    Windows checked lexically on failure). Windows reports these through `ERROR_ACCESS_DENIED` / `ERROR_ALREADY_EXISTS` (and `ERROR_INVALID_PARAMETER` for a target below a file), which are reclassified from the two paths' attributes;
    a directory onto an existing file is refused before any rename is tried (`NotADirectory`), since the replace flags would put the directory over the file;
    a source or target another process holds open without delete sharing is `ResourceBusy` (`ERROR_SHARING_VIOLATION`) or `PermissionDenied` (`ERROR_ACCESS_DENIED`). The `mv` column of the matrix is the same on all three platforms, tested in "rename: replace, directories, own subtree, names, other filesystems" (which also replaces a read-only and an open target everywhere).
  - `rename_exchange(w, a, b) -> Result[Unit, IoError]` atomically swaps two existing entries (files, directories or links;
    each keeps its inode under the other name): Linux `renameat2(RENAME_EXCHANGE)` (3.15+, raw syscall), macOS / iOS `renamex_np(RENAME_SWAP)`. Windows has no such primitive and returns an `Err` of kind `Unsupported` (`ioerr::is_unsupported(e)`;
    the message starts with `unsupported: `);
    so do `ENOSYS` / `ENOTSUP` / `EINVAL` from a kernel or filesystem that cannot exchange (`EINVAL` also covers swapping a directory into its own subtree;
    the raw `errno` stays in `code`). Entries on different filesystems are `CrossesDevices` (`EXDEV`);
    a missing side is `NotFound` and nothing moves.
    Callers without exchange fall back to `fs_rename(a, a.bak)`, `fs_rename(b, a)`, `fs_rename(a.bak, b)` — not atomic: a crash in between leaves `a.bak` to recover from.
  - `rename_noreplace(w, from, to) -> Result[Unit, IoError]` renames `from` to `to` without ever replacing another file, directory or link, checked and renamed in one kernel step (publishing a prepared directory under a name that must be new, with no window for another process): Linux `renameat2(RENAME_NOREPLACE)` (3.15+, raw syscall), macOS / iOS `renameatx_np(RENAME_EXCL)`, Windows the handle rename of `rename` with none of its flags (`REPLACE_IF_EXISTS`, `POSIX_SEMANTICS` and `IGNORE_READONLY_ATTRIBUTE` only qualify replacing), falling back to `MoveFileExW` without `MOVEFILE_REPLACE_EXISTING` where `rename` falls back.
    Guaranteed: another file, directory or link at `to` is never replaced: when `to` is taken by one (a directory empty or not, a link dangling included), it is `AlreadyExists` and neither side changes.
    A failure for another reason is reported as that reason, also when `to` exists: on POSIX a missing `from` or parent of `to` is `NotFound` and otherwise it fails as `rename` does (names, `CrossesDevices`);
    on Windows only a name collision reported by the rename itself is `AlreadyExists`, and any other failure (opening the source included) is reported with the system's own code and its generic kind, which can be coarser than what `rename` reports for the same input (`rename` refines some of them).
    When `to` names the file `from` names (the same path, a name the filesystem takes as the same, or another hard link of it), the result is the platform's and is not to be relied on (a case-only rename is `rename`'s job).
    Measured: the same path is `AlreadyExists` on Linux and succeeds with nothing changed on macOS and Windows;
    another hard link is `AlreadyExists` on Linux and macOS, while Windows succeeds, removing the name `from` and leaving the file under `to`;
    a case variant on a case-insensitive volume succeeds and renames the entry to it (measured on macOS and on Windows NTFS).
    In none of these is another file replaced.
    `ENOSYS` / `ENOTSUP` / `EINVAL` from a kernel or filesystem that cannot do it are `Unsupported`, as for `rename_exchange` (on POSIX `EINVAL` also covers a directory into its own subtree;
    on Windows that case is a failure with the system's code, as above);
    there is no fallback that checks first and then renames, since that reopens the window.
    Tests: "rename_noreplace refuses every existing target and leaves both sides as they were" and "rename_noreplace when to names from itself: each platform's answer, no other entry touched" (on Windows the second checks the invariants and prints its results).
  - `symlink(w, target, link) -> Result[Unit, IoError]` stores `target` verbatim (relative targets resolve against the link's directory): POSIX `symlink`;
    Windows `CreateSymbolicLinkW` with `/` in the target turned into `\`, `SYMBOLIC_LINK_FLAG_DIRECTORY` when the target (resolved against the link's directory) is an existing directory, else a file link (Go `os.Symlink`), and `SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE` (retried without it where rejected);
    without Developer Mode or the symlink privilege the OS error is returned as is.
  - `symlink_file(w, target, link)` and `symlink_dir(w, target, link)` have the same signature and behavior as `symlink` on POSIX.
    On Windows they select the file or directory flag explicitly without probing the target, including for dangling links.
  - `read_dir_unsorted(w, path) -> Result[Array[DirEntry], IoError]` preserves native enumeration order, which may vary between calls.
    Entries and errors follow `read_dir`.
    `read_dir_names_unsorted(w, path) -> Result[Array[String], IoError]` returns just the names in native order, excluding `.` and `..`, with the same directory errors and no per-entry type probes.
    `hard_link(w, src, dst) -> Result[Unit, IoError]` creates another name for an existing file on the same filesystem without replacing an existing destination (POSIX `linkat(..., 0)` without following a final source symlink, Windows `CreateHardLinkW`).
    `utimes_nofollow_now(w, path) -> Result[Unit, IoError]` sets access and modification times to now on the final entry itself, including a dangling symlink (`utimensat` with `AT_SYMLINK_NOFOLLOW`, Windows `SetFileTime` on a handle opened with `FILE_FLAG_OPEN_REPARSE_POINT`).
  - Locks (Rust 1.89 `File::lock` family) on an open `File` (e.g. `open(w, p, OpenOptions::{ ..open_options(), write: true, create: true })`): `lock(w, f)` (exclusive, blocking), `lock_shared(w, f)` (blocking), `try_lock(w, f) -> Result[Bool, IoError]` / `try_lock_shared(w, f) -> Result[Bool, IoError]` (`Ok(false)` when another handle holds a conflicting lock), `unlock(w, f)` (`Ok` when none is held). POSIX `flock(LOCK_EX | LOCK_SH [| LOCK_NB])` on the open file description (`EINTR` retried);
    Windows `LockFileEx` on byte 0 (the `pion_fs_trylock` range) with `LOCKFILE_EXCLUSIVE_LOCK` / `LOCKFILE_FAIL_IMMEDIATELY`. Locks conflict between handles even within one process, are released by `unlock`, `close` or the holder's death (kill included), and are advisory on POSIX;
    on Windows the locked byte 0 is also unreadable / unwritable through other handles.
    `lock_whole(w, f) -> Result[Unit, IoError]` and `try_lock_whole(w, f) -> Result[Bool, IoError]` take exclusive locks with the same blocking and contention behavior as `lock` and `try_lock`.
    `try_lock_shared_whole(w, f) -> Result[Bool, IoError]` takes a shared whole-file lock without waiting, returning `Ok(false)` on contention.
    POSIX uses the same advisory `flock`.
    Windows locks from offset zero for 2^64 − 1 bytes, overlapping byte-zero locks.
    Shared locks allow other readers and exclude writers, while exclusive locks also exclude readers.
    Both `unlock` and `close` release the acquired ranges.
    Re-locking a handle that already holds a lock is unspecified (as in Rust).
    `mark_lock_owner(w, f) -> Result[Unit, IoError]` takes a whole-file POSIX record write lock (`fcntl(F_SETLK)`) on a writable handle without waiting, returning `WouldBlock` on contention.
    This lock can coexist with `flock` on the same descriptor on Linux local filesystems.
    On Darwin, an exclusive `flock` can cause `WouldBlock` even on the same descriptor.
    POSIX record locks belong to the process.
    Closing any descriptor for the same inode in that process or exiting releases its record locks.
    `unlock(w, f)` only releases the `flock` or `LockFileEx` locks.
    `lock_owner(w, f) -> Result[LockOwner, IoError]` uses `fcntl(F_GETLK)` to query a conflict with a hypothetical whole-file write lock, accepts a read-only handle, and neither takes a lock nor waits for one.
    `LockOwner` is `Unlocked` when there is no conflict, `Locked(Int)` when the kernel reports a positive PID, or `LockedUnknownPid` when there is a conflict without a positive PID.
    On Darwin a conflicting `flock` can appear as `LockedUnknownPid`.
    A process's own record locks never count as conflicts, so querying when only that process holds a lock returns `Unlocked`.
    On Windows, both functions return `Unsupported` for open handles.
    Closed handles return `InvalidInput` on all platforms.
  - Byte-range locks use an absolute `offset : Int64` and `len : Int64` measured in bytes.
    A positive length selects `[offset, offset + len)`, a negative length selects `[offset + len, offset)`, and zero selects from `offset` through EOF, including future growth.
    Ranges may start beyond EOF and leave the file size and cursor alone.
    A negative offset, an included byte outside the nonnegative `Int64` range, or a closed file returns `InvalidInput`.
    `lock_range(w, f, offset, len)` and `lock_range_shared(w, f, offset, len)` return `Result[Unit, IoError]` and wait for exclusive or shared access, respectively.
    `try_lock_range(w, f, offset, len)` and `try_lock_range_shared(w, f, offset, len)` return `Result[Bool, IoError]` with `Ok(true)` on acquisition and `Ok(false)` on contention.
    POSIX uses advisory process-owned record locks (`fcntl(F_SETLKW)` for blocking, `F_SETLK` for nonblocking, retrying `EINTR` and treating `EACCES` / `EAGAIN` as contention on nonblocking acquisition).
    On POSIX, a shared lock requires read access and an exclusive lock requires write access.
    Closing **any** descriptor for the same inode in that process or exiting releases all of its record locks on that inode, including ones acquired through other descriptors.
    A database using these locks must coordinate access and descriptor lifetime per inode, for example with a process-wide handle pool keyed by inode.
    Windows uses `LockFileEx` with synchronous handles and `LOCKFILE_FAIL_IMMEDIATELY` for nonblocking requests.
    Windows enforces byte-range locks on ordinary I/O through other handles, and handle closure releases that handle's locks, potentially lazily.
    `unlock_range(w, f, offset, len) -> Result[Unit, IoError]` releases the process's record locks within a range on POSIX (`F_SETLK` with `F_UNLCK`).
    On Windows `UnlockFileEx` requires the same normalized range and handle as the acquisition.
    `unlock(w, f)` pairs with the `lock` and `lock_whole` families; use `unlock_range` with byte-range locks.
    `lock_owner_range(w, f, offset, len, shared : Bool) -> Result[LockOwner, IoError]` queries a conflict with a hypothetical shared or exclusive lock without acquiring one (`F_GETLK` on POSIX, `Unsupported` on Windows).
    It follows the same read-only and PID rules as `lock_owner`.
    The range operations use the native locks that SQLite's default POSIX and Win32 VFS use for rollback-journal locking, including the pending and reserved bytes at `0x40000000` and `0x40000001`.
  - Error kinds (asserted by kind, never by text, in `std/fs/fs_test.pion` on macOS, Linux and Windows): `NotFound` — a missing path or parent for every path-taking API (`open*`, `create`, `stat`, `lstat`, `remove_*`, `read_dir`, `copy_file` source or destination directory, `create_temp*` directory, the walk root, `rename_exchange` sides, `set_permissions`, `read_link`, `read_file`, the directory of `write_file` / `write_atomic` / `atomic_create`, either side of `copy_all` / `move_path`;
    `try_exists` answers `Ok(false)` and `create_dir_all` creates);
    `AlreadyExists` — `create_new` (and `create_temp*` after 10,000 collisions) when anything exists there, `rename_noreplace` when another entry is at its target, `symlink` onto an existing name (Windows answers `ERROR_ACCESS_DENIED` onto a directory;
    reported as `AlreadyExists`) (`create_dir` keeps `Ok(false)`);
    `IsADirectory` — opening a directory for writing / appending / truncating (Windows: `ERROR_ACCESS_DENIED` or, for `CREATE_ALWAYS`, `ERROR_FILE_EXISTS` on a directory without `create_new`, or a backup-semantics directory handle opened for writing, is reported as `IsADirectory`), `read` on a directory handle (Windows: any `ReadFile` failure on a directory handle), `remove_file` on a directory (macOS `EPERM` and Linux `EISDIR` both become `IsADirectory`), `copy_file` of a directory;
    `NotADirectory` — `remove_dir` and `read_dir` on a non-directory (Windows: `read_dir` reopens a path `FindFirstFileExW` refused, so a file is `NotADirectory` and a link loop `FilesystemLoop`), a path that continues below a file (`f/x`: POSIX `ENOTDIR`;
    Windows `ERROR_PATH_NOT_FOUND` whose nearest existing ancestor is a file or a link to one — `FilesystemLoop` when it is a looping link, `NotFound` when it is missing or a dangling link — for every path-taking entry, `copy_file` and `symlink` included);
    `DirectoryNotEmpty` — `remove_dir` of a non-empty directory;
    `PermissionDenied` — opening a read-only file for writing (POSIX mode bits, Windows `FILE_ATTRIBUTE_READONLY`), and on POSIX anything below a mode-`000` directory (a superuser bypasses both: the test prints a `SKIPPED` line);
    `FilesystemLoop` — a final link refused by `open_read_nofollow` (Windows: any reparse point) or following a symlink loop (`open`, `stat`, `canonicalize` — POSIX `ELOOP` or more than 32 hops, Windows `ERROR_CANT_RESOLVE_FILENAME` — `copy_file`, `read_dir`);
    `CrossesDevices` — `rename_exchange` across filesystems (constructible in tests only on Linux with a separate `/dev/shm`;
    macOS and Windows print a `SKIPPED` line);
    `InvalidInput` — empty / NUL / (Windows) invalid-UTF-8 paths, invalid `OpenOptions`, `read` with `max_bytes <= 0`, `set_len` below `0`, `remove_all` of a root or a path ending in `.` / `..`, a `create_temp*` pattern with a separator, negative seeks, and every handle operation on a closed `File`;
    `InvalidData` — `read_line` past `max_line`;
    `InvalidInput` also for `set_permissions` with a mode outside `0..=0o7777`, `read_link` of a non-link, `write_atomic` / `atomic_create` of a path ending in a separator, `.` or `..` or a root, `atomic_commit` after a commit / abort / `close`, and `copy_all` of special files or with `dst` equal to or inside `src`;
    `InvalidData` also for `read_to_string` of bytes that are not UTF-8;
    `FileTooLarge` — `read_file` past the `Bytes` limit, and a write past `RLIMIT_FSIZE` (`EFBIG`;
    `std/fs/e2e` step 11);
    `Unsupported` — `rename_exchange` where it cannot exchange, `rename_noreplace` where it cannot refuse in the same step;
    `OutOfMemory` — allocation failures in the glue;
    everything else is mapped by `std/ioerr`'s table (`Other` when unmapped, e.g. a zero-byte write).
  - Error-kind matrix (one `test "matrix: ..."` per row in `std/fs/fs_test.pion`, run on macOS, Linux and Windows;
    `f` a file, `d` a directory, `m` missing, `a` a symlink in a loop). Columns: **open** = `open` / `open_read` (read), **cr** = `create`, **app** = `open_append`, **st** / **lst** = `stat` / `lstat`,
    **mk** = `create_dir`, **rmd** = `remove_dir`, **rmf** = `remove_file`, **rma** = `remove_all`, **rd** = `read_dir`, **walk**, **cp<** / **cp>** = `copy_file` source / destination,
    **tmp** = `create_temp` / `create_temp_dir` directory, **canon** = `canonicalize`, **xchg** = `rename_exchange`, **ln** = `symlink` link, **mv** = `rename` (either side), **mkp** = `create_dir_all`,
    **chm** = `set_permissions`, **rl** = `read_link`, **rf** = `read_file`, **wf** = `write_file`, **wa** = `write_atomic` / `atomic_create`, **cpa<** / **cpa>** = `copy_all` source / destination,
    **tx** = `try_exists`, **mvp** = `move_path` (either side;
    on one filesystem it is `rename`, so its cells are also checked through the forced copy branch `move_impl(.., true)`). Kinds: NF `NotFound`, AE `AlreadyExists`, ID `IsADirectory`, ND `NotADirectory`, DNE `DirectoryNotEmpty`, PD `PermissionDenied`, FL `FilesystemLoop`, II `InvalidInput`, ok = succeeds, · = not applicable.
    On Windows **xchg** is always `Unsupported` after its argument checks.

    | situation | open | cr | app | st | lst | mk | rmd | rmf | rma | rd | walk | cp< | cp> | tmp | canon | xchg | ln | mv | mkp | chm | rl | rf | wf | wa | cpa< | cpa> | tx | mvp |
    |---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
    | missing (`m`, `m/x`) | NF | NF | NF | NF | NF | NF | NF | NF | ok | NF | NF | NF | NF | NF | ok¹ | NF | NF | NF | ok¹¹ | NF | NF | NF | NF | NF | NF | NF | false | NF |
    | exists | AE² | ok | ok | ok | ok | ok(false) | · | · | · | · | · | · | ok | · | ok | ok | AE | ok¹⁰ | ND | ok | II¹² | ok | ok | ok | ok | AE | true | ok¹⁰ |
    | a directory where a file is meant (`d`) | ID³ | ID | ID | ok | ok | ok(false) | · | ID | ok | ok | ok | ID | ID | ok | ok | ok | AE | ID | ok | ok | II¹² | ID | ID | ID | ok | AE¹³ | true | ID |
    | through a file (`f/x`), or a file where a directory is meant | ND | ND | ND | ND | ND | ND | ND⁴ | ND | ND | ND⁴ | ND | ND | ND | ND | ok¹ | ND | ND | ND | ND | ND | ND | ND | ND | ND | ND | ND | ND | ND |
    | non-empty directory | · | · | · | · | · | · | DNE | ID | ok | · | · | · | · | · | · | · | · | DNE | · | · | · | · | · | · | · | ok¹⁴ | · | DNE |
    | no permission | PD⁵ | PD | PD | PD⁶ | PD⁶ | PD⁶ | PD⁶ | PD⁶ | PD⁶ | PD⁶ | PD⁶ | PD⁶ | PD | PD⁶ | ok¹ | PD⁶ | PD⁶ | PD⁶ | PD⁶ | PD⁶ | PD⁶ | PD⁶ | PD⁵ | PD⁶ ¹⁵ | PD⁶ | PD⁶ | PD⁶ | PD⁶ |
    | symlink loop (`a`, `a/x`) | FL | FL | FL | FL | FL⁷ | FL | FL | FL⁷ | FL⁷ | FL | FL⁷ | FL | FL | FL | FL | FL⁷ | FL | FL⁷ | FL | FL | FL⁷ | FL | FL | FL⁷ | FL⁷ | FL | FL | FL⁷ |
    | empty path / embedded NUL | II | II | II | II | II | II | II | II | II | II | II | II | II | II⁸ | II | II | II | II | II | II | II | II | II | II | II | II | II | II |
    | invalid UTF-8 | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ | II⁹ |
    | trailing separator (`f/`, `d/`, `ln/`) | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ¹⁶ | ok | ND¹⁷ | ok⁷ | ND¹⁷ | ND¹⁷ | II | ok⁷ | ok⁷ | · | ok⁷ |

    ¹ `canonicalize` resolves the longest existing prefix and appends the rest lexically, so a missing, unreachable or below-a-file tail is not an error.
    ² With `create_new`, also onto a directory;
    without it `open` succeeds.
    ³ Writing / truncating / appending;
    `open_read` of a directory succeeds and `read` on the handle is ID.
    ⁴ `remove_dir` / `read_dir` on `f` itself are ND too;
    `walk(f)` lists the file.
    ⁵ Opening a read-only file (POSIX mode bits, Windows `FILE_ATTRIBUTE_READONLY`) for writing, truncating or appending;
    `copy_file` onto one.
    ⁶ POSIX, below a mode-`000` directory (a superuser bypasses it: the test prints `SKIPPED`);
    not constructible on Windows without an ACL API beyond kernel32 (`SKIPPED` line). ⁷ On `a/x`;
    acting on the link `a` itself succeeds (`lstat`, `remove_file`, `remove_all`, the walk root, exchanging it). ⁸ For `create_temp*`, `dir == ""` means `temp_dir`;
    a NUL in `dir` or `pattern` is II.
    ⁹ Windows (strict UTF-8 to UTF-16, `canonicalize` included). POSIX passes names as bytes: a missing one is NF and creating one succeeds where the filesystem stores bytes (Linux) and is `InvalidFilename` where it does not (APFS: `EILSEQ`). ¹⁰ `rename` onto an existing file replaces it atomically;
    a directory onto an empty directory replaces it (Windows: `AlreadyExists` only on the `MoveFileExW` fallback). ¹¹ `create_dir_all` creates the missing levels.
    ¹² Not a link: `InvalidInput` (POSIX `EINVAL`). ¹³ `dst` names the copy: a file is never put inside an existing directory.
    ¹⁴ An existing directory at `dst` is merged into;
    files and links already there are `AlreadyExists`. ¹⁵ `write_atomic` onto a read-only *file* in a writable directory succeeds (it replaces the name) and keeps the file read-only;
    `write_file` there is PD.
    ¹⁶ The existing entries' trailing-separator behaviour is the paragraph at the top (tested in "trailing separators never make remove_all follow a link or escape . / .."). ¹⁷ A trailing separator names a directory: `f/` is ND, `d/` is fine for `set_permissions` and ID for `read_file`;
    `write_file` of a missing `new/` is ID when its parent exists, NF otherwise ("matrix: trailing separators on the new entry points"). Not constructible in tests: `StorageFull`, `ReadOnlyFilesystem`, `ResourceBusy`, `FileTooLarge`, `OutOfMemory`, `InvalidFilename` from length limits;
    `CrossesDevices` only on Linux with a separate `/dev/shm` (`kinds: crossing filesystems ...`).
  - `std/fs/e2e/app` (`[test] build_bin = true`;
    its `test "..." (w : World)` blocks drive the executable through `std/cmdtest`, and `std/fs/e2e/run_e2e.sh <pionc>` runs `pionc test` on it) checks `rm -rf`, `cp -r` (links copied as links, like `cp -R`) and `find` (`-L`, `-maxdepth`, pruning) written only with `std/fs` over a fixture with Unicode names, an empty file, a read-only file and links (created with `symlink`;
    on Windows only where the runner may create them, else the link-free fixture is used and the test says so) out of the tree and back to an ancestor (outside content must stay intact), an FNV-1a 64 streaming hash of a 2.4 MB file against an independent computation in the test, file locks raced between processes started through `std/proc` (holder / waiter / killed holder / shared holders), synchronized only on the children's output lines, and the two caller-side `ioerr` patterns: `config` (a missing config file gives the defaults via `ioerr::is_not_found`, a directory is reported as `is_a_directory` with exit code 2) and `upcase` (a `Result[Unit, String]` function applying `?` to `fs::open_read` / `create` / `read_line` / `write_str` / `close`;
    a missing input reports the message with the path and creates no output). `run_e2e.sh` then checks, still in shell, `copy_all` over a fresh fixture (same tree as `cp -r`, bytes, read-only bit and link targets, nothing from outside;
    a second copy is `already_exists`, a copy into itself `invalid_input` and creates nothing);
    `mv` written with `move_path` (one rename on the same filesystem;
    on Linux with a separate `/dev/shm`, a file and the whole fixture tree really cross filesystems — links and read-only bit kept, sources gone — elsewhere a `SKIPPED` line);
    two processes running `create_dir_all` over one 30×30 tree at once;
    two processes each `write_atomic`-ing one file 20 times while a third reads it 40 times with `read_file` (every read is exactly one writer's content;
    no temporary left);
    a `write_atomic` past `RLIMIT_FSIZE` (`ulimit -f` with `SIGXFSZ` ignored: `file_too_large`, nothing left in the directory), `read_file` of a FIFO, and `copy_all` / `remove_all` of a 100-level tree under `ulimit -n 64` (`other`, code `EMFILE`, no descriptor leaked, the copied part kept with its unfinished directories at `0o700`) (POSIX;
    Windows prints a `SKIPPED` line).
- **`std/rand`**: the operating system's CSPRNG with `libpionrt.a` `+0 B` (`std/rand/csrc/rand_posix.c` for macOS / iOS / Linux / Android, `std/rand/csrc/rand_win.c` for Windows, linked only when `rand` is imported). A package of its own (as in Go and Rust), and with no DLL import of its own on Windows: a program importing `os` + `rand` imports exactly the DLLs of one importing only `os`. Every function takes `World` and fails with an `ioerr::IoError`: `InvalidInput` for a bad argument (code `0`), `Unsupported` when Windows has neither CSPRNG to load, otherwise the OS error's kind, code and text:
  - `random_bytes(w, n : Int) -> Result[Bytes, IoError]` (`n == 0` → empty, `n < 0` → `InvalidInput`): Linux / Android the `getrandom` syscall (`SYS_getrandom`, flags `0`: blocks only until the kernel pool is first initialized;
    ≤ 1 MiB per call, `EINTR` / short reads retried), falling back to reading `/dev/urandom` (`O_CLOEXEC`) on `ENOSYS` (kernels before 3.17) or `EPERM` (seccomp);
    macOS / iOS `arc4random_buf` (cannot fail);
    Windows `ProcessPrng` from `bcryptprimitives.dll` (Windows 10+, as Go and Rust use;
    cannot fail), else `RtlGenRandom` (`advapi32!SystemFunction036`, ≤ 1 GiB per call) on older systems — both resolved once at run time with `LoadLibraryExW(…, LOAD_LIBRARY_SEARCH_SYSTEM32)` + `GetProcAddress` (no import-table entry);
    `Err` when neither can be loaded.
  - `random_hex(w, n_bytes : Int) -> Result[String, IoError]`: `2 * n_bytes` lowercase hex digits (`n_bytes >= 2^30` is `InvalidInput`: the length would overflow `Int`). `random_u64(w) -> Result[UInt64, IoError]`: 8 bytes, big-endian.
    `random_below64(w, n : Int64) -> Result[Int64, IoError]` / `random_below(w, n : Int) -> Result[Int, IoError]`: uniform in `[0, n)` without modulo bias — 64-bit draws below `2^64 mod n` are rejected (OpenBSD `arc4random_uniform`), fewer than half of all draws in the worst case;
    `n <= 0` is `InvalidInput`.
  - Wasm32: as `std/os` — `pion_rand_fill` is a host import the standard bridges do not provide.
- **`std/cmdtest`**: end-to-end tests of command-line programs from `test "name" (w : World)` blocks (Rust `assert_cmd` + `trycmd` / `insta`, Go `testscript`), pure Pion over `std/proc`, `std/fs` and `std/regex` (`libpionrt.a` `+0 B`;
  native targets only, like `std/proc`). Typically `cmdtest = { std = true }` under `[dev-dependencies]` of a package with `[test] build_bin = true`;
  example and self-test: `std/cmdtest/e2e/app`.
  - Program: `bin(w) -> Cmd` (the package's own executable, `PION_TEST_BIN`), `bin_of(w, pkg)` (`PION_TEST_BIN_<pkg>`: another declaring package of the same run), `cmd(program)` (any program;
    no separator → `PATH` lookup as in `std/proc`);
    `test_bin_path(w)`, `test_bin_path_of(w, pkg)`, `test_pkg_dir(w)` (`PION_TEST_PKG_DIR`, set for every package), `test_pkg_dir_of(w, pkg)` (`PION_TEST_PKG_DIR_<pkg>`). A missing or empty variable fails the test with a message naming the `pion.toml` fix.
  - `Cmd` builder (mutates and returns the command, so calls chain): `.arg(a)`, `.args(xs)` (verbatim, no shell), `.env(k, v)`, `.env_remove(k)`, `.env_clear()` (start from an empty environment;
    later `.env` entries are still passed), `.current_dir(dir)` (the child's cwd only), `.stdin(bytes)` / `.stdin_str(s)` (written, then stdin is closed;
    empty by default, so stdin is closed at once and a reader sees EOF instead of hanging), `.timeout_ms(ms)` (deadline for the whole run, default `DEFAULT_TIMEOUT_MS = 60000`;
    `<= 0` restores the default), `.kill_group_on_reap(on)` (default `true`: as soon as the command exits, what it left running in its process group is killed, `std/proc`'s `kill_group_on_reap`, so a test leaks no background processes into later tests and a background process holding its stdout does not hold `output` / `Running::wait` until the deadline;
    `false` lets them run on — POSIX until they end, and the run then lasts until such a process closes the command's pipes or the deadline passes;
    on Windows they are still ended when the command's handle is closed, at the end of `output` / `wait`, because the command's Job Object kills on close;
    a process in a session or group of its own, such as one from `proc::spawn_detached`, is never touched).
  - `.run(w) -> Result[Output, ioerr::IoError]` (`Err` only when the program cannot be started or a pipe fails) and `.output(w) -> Output` (fails the test on `Err`). stdin, stdout and stderr go through `proc::child_communicate` (one multiplexed wait — `poll` on POSIX, overlapped I/O on all three pipes on Windows — so a child that fills one pipe never deadlocks, a silent stream costs nothing, and writing stdin never blocks past the deadline);
    the same deadline bounds waiting for the exit.
    At the deadline the child's process tree is killed (`child_kill_tree`) and `timed_out` is set.
    `Output { code, signal, timed_out, stdout : Bytes, stderr : Bytes, argv }`: `code` is the exit code, `-1` after a signal (`signal` set) or a timeout;
    `.stdout_text()` / `.stderr_text()` decode UTF-8 and turn `\r\n` into `\n` (`normalize_newlines`).
  - Assertions (each returns the `Output` so they chain;
    a failure panics, which fails the current test, with the full command, its status, stdout and stderr): `.assert_code(n)`, `.assert_success()`, `.assert_failure()` (a normal non-zero exit;
    a timeout or signal does not count), `.assert_stdout_eq(s)` / `.assert_stderr_eq(s)` (with a unified line diff `diff_lines(want, got)`: `--- expected` / `+++ actual`, `@@ -<line> +<line> @@` hunks with 3 lines of context, a note when only the final newline differs, and a first-difference summary past 4000 lines), `.assert_stdout_contains(s)` / `.assert_stderr_contains(s)`, `.assert_stdout_matches(re)` / `.assert_stderr_matches(re)` (`std/regex`).
  - Snapshots: `assert_snapshot(w, name, actual, rules)` compares with `<PION_TEST_PKG_DIR>/snapshots/<name>.snap` (`name` must match `[A-Za-z0-9_.-]+` and not be `.` / `..`), `assert_snapshot_at(w, path, actual, rules)` with any file, `Output::assert_snapshot(w, name, rules)` with a `status: ...` / `--- stdout` / `--- stderr` rendering of a whole run (`trycmd` style);
    `snapshot_check(w, path, actual, rules, update) -> Result[Unit, String]` is the non-panicking core (its `Err` is the mismatch text to show, not a system error, so it stays a `String`).
    Text is newline-normalized and rewritten by `rules : Array[Redaction]` in order — `Literal(from, to)` (an empty `from` is a no-op) and `Pattern(regex, to)` (every `std/regex` match), e.g. temp paths and durations — before it is compared or written.
    A mismatch fails with the unified diff;
    a missing file fails with the actual text and the command that creates it.
    With `PION_UPDATE_SNAPSHOTS=1` (`update_mode(w)`) the file is written instead (a fresh exclusive temp file next to it, then an atomic rename, so concurrent updates never share a temp file;
    `snapshots/` is created by `assert_snapshot`).
  - Background commands: `.start(w) -> Result[Running, ioerr::IoError]` / `.background(w) -> Running` (fails the test on `Err`) start the command with the same program, arguments, environment and directory as `run`, in its own process group, and return at once;
    the command's deadline counts from the start.
    `Running`: `.pid`;
    `.signal(w, sig)` (`proc::child_signal_tree` to its group;
    Windows: `SIGTERM` / `SIGKILL` end its Job, `SIGINT` is a Ctrl+Break);
    `.read_line(w) -> Option[String]` (the next stdout line without `\n` / `\r\n`, `None` at the end of stdout);
    `.wait_for_line(w, needle) -> String` (reads until a line contains `needle`, e.g. a server's ready line);
    `.write_stdin(w, bytes)`;
    `.wait(w) -> Output` (writes the `Cmd::stdin` data, collects the rest of stdout — `Output.stdout` holds the whole stream, lines already read included — and stderr, and waits, killing the group at the deadline like `run`). Reading or waiting past the deadline, a failed signal or read fails the test, killing the command first and showing the stdout read so far.
    `wait_until(w, timeout_ms, cond : () -> Bool) -> Bool` checks `cond` at once and then with a 1 ms .. 50 ms backoff until it holds or `timeout_ms` passes (`< 0`: no limit) — for conditions with no event to wait on (a file a background command writes);
    a command that says when it is ready is better waited on with `wait_for_line`. Built on `proc::start`, `proc::child_read_stdout_timeout`, `proc::child_signal_tree`, `proc::child_communicate` and `proc::child_wait_until` (kernel exit notification, no polling).
  - A failed assertion names its number among the assertions run on that `Output` (`cmdtest: assertion #2 on \`prog --flag\` failed: ...`), and shows a `bin(w)` / `bin_of(w, pkg)` program by its package name (the executable's name without `.exe` and the build cache's `_<16 hex>` suffix) instead of its path in the cache; the test's name and the failing line come from `pionc test` and the panic location.
  - Not covered yet: feeding a command its stdin slowly (a test paces `Running::write_stdin` with `sleep_ms`, there is no rate-limited writer), and a pseudo-terminal mode (a program that needs a terminal is driven with `proc::pty_spawn` directly).
  - Time in snapshots: output that holds wall-clock times differs per run and per time zone.
    Pin the zone for the child (`.env("TZ", "UTC")`;
    POSIX `localtime` honours it) and redact what still varies (`Redaction::Pattern("[0-9]{2}:[0-9]{2}:[0-9]{2}", "[time]")`, durations `Pattern("[0-9]+ ms", "[ms]")`). On Windows the zone may come from the system settings whatever `TZ` says, so a snapshot that must match there redacts dates and times with `Redaction::Pattern` instead of relying on `TZ`.
  - Temporary directories: `temp_dir(w, label) -> TempDir` (a fresh `0700` directory `cmdtest-<label>-*` under the system temp dir), `.path`, `.join(rel)`, `.write(w, rel, content)` (parents created), `.close(w)` (removes the tree;
    idempotent), and `with_temp_dir(w, label, body)`. A panicking test leaves its directory behind (the test process ends).
- **`std/regex`**: pure-Pion Thompson NFA executed by a Pike VM — linear time in the input for every pattern (no backtracking, no ReDoS). Syntax: literals, `.`, `\d \D \w \W \s \S`, classes `[...]`/`[^...]` with ranges, groups, `|`, greedy and lazy `* + ? {n} {n,} {n,m}`, anchors `^ $`;
  matching is UTF-8 aware.
  API: `compile(pattern) -> Result[Regex, String]` (errors carry the byte offset), `is_match`, `find`, `find_at`, `find_all -> Array[Match]` (byte offsets), `replace_all`, `escape`, `program_size`.
  `is_match_bytes(re, b : Bytes, start, end) -> Bool` and `find_bytes_span(re, b, start, end) -> Option[(Int, Int)]` match `b[start .. end)` without building a `String` (`^` / `$` at `start` / `end`;
  a range outside `b` panics).
  `new_matcher(re) -> Matcher` keeps the VM arrays for reuse (`Matcher::is_match`, `Matcher::find_at`, `Matcher::is_match_bytes`, `Matcher::find_bytes_span`;
  one per thread, while `Regex` stays immutable and `Send`).
  `compile` records the literal every match starts with: a pattern that is only that literal is searched with `simd_find_str` / `simd_find_bytes` alone, `is_match` of a pattern that can match empty after its literal (`fn[ ]+` = `fn ` + `[ ]*`) is one literal search, and otherwise the VM jumps to the next occurrence of the literal whenever it has no live thread — still linear in the input.
- **`std/tls`**: System-native TLS 1.2/1.3 client and server with zero OpenSSL dependency on macOS, iOS, Android, and Windows and no link-time OpenSSL dependency on Linux (the system `libssl` is loaded at run time), implemented via platform-conditional `[link.linux]` / `[link.macos]` / `[link.ios]` / `[link.android]` / `[link.windows]` C shims in `std/tls/csrc/` (`+0 B` in `libpionrt.a`):
  - **macOS**: Apple `Network.framework` + `Security.framework` + `CoreFoundation` (`csrc/tls_macos.c`, `-fblocks`), **opened on first use, not linked**: a program that imports `std/tls` but never uses TLS starts like one that does not (no framework mapped before `main`). The first TLS entry point `dlopen`s the three frameworks by absolute path (`/System/Library/Frameworks/<X>.framework/<X>`) and resolves the 73 symbols the file uses (63 functions, 10 data symbols) into a table whose pointer types are `__typeof__(&symbol)` from the SDK headers — no prototype is written by hand;
    `#define symbol (*p_symbol)` after every SDK header routes the rest of the file through it.
    The table is filled in a loop over one row per symbol (name, framework, slot), 464 code bytes.
    One `pthread_once` loads the whole table or none of it: a missing framework or symbol makes every entry point return the same `Err` naming it.
    Of the 26 C functions the file exports on macOS, 22 pass that gate first;
    the other four use no framework (`pion_tls_version`, `pion_tls_native_connect`, `pion_tls_android_set_vm`, and the test hook `pion_tls_test_fail_load`).
    The e2e calls the test hook `pion_tls_test_fail_load(symbol)` (nothing reads the environment) to make the load fail at four symbols — one per framework and the global block constant `_nw_parameters_configure_protocol_default_configuration` — and checks that connect, wrap and listen all fail cleanly with that error;
    it also checks with `pionc diag deps` that libSystem is the only dynamic dependency.
    The one symbol typed from a declaration in the file instead of an SDK header is `SecIdentityCreate` (exported by Security.framework, declared only in Apple's private `SecIdentityPriv.h`). The first TLS use costs about the same time as before;
    its peak RSS is about 3 MiB higher (macOS ARM64: 11.2 → 14.2 MiB for one local handshake), almost all clean, shared dyld-cache pages that `dlopen` / `dlsym` touch — the process's dirty footprint (`footprint`) differs by about 0.15 MiB.
    iOS links the frameworks as before (`TARGET_OS_OSX`);
    uses the system trust store (honouring `SSL_CERT_FILE` via exclusive anchors) and in-memory `SecCertificateCreateWithData` / `SecKeyCreateWithData` / `SecIdentityCreate` for server mode with zero Keychain writes and zero Homebrew OpenSSL.
  - **iOS** (`ios_arm64`, `ios_sim_arm64`): the macOS client (`csrc/tls_macos.c` under `TARGET_OS_IPHONE`, same frameworks) with the system trust store;
    server `tls_listen` / `tls_accept` return an explicit unsupported error (`SecIdentityCreate` is macOS-only).
  - **Android** (`android_arm64`, `android_x64`): system `javax.net.ssl.SSLEngine` (Conscrypt) over POSIX sockets via JNI (`csrc/tls_android.c`, zero bundled TLS library);
    uses the Android system trust store (and app Network Security Config, or `SSL_CERT_FILE` via an exclusive in-memory `KeyStore`), enforces TLS 1.2 minimum, SNI, and HTTPS endpoint identification (plus Android's default `HostnameVerifier` on device). Hosts register the process `JavaVM*` via `tls_android_set_jvm(vm)` / `pion_tls_android_set_vm(vm)` (or link a host exporting weak `invar_android_vm()`). Client-only: `tls_listen` / `tls_accept` and `verify_cert = false` return explicit unsupported errors.
  - **Windows**: Windows `Schannel` (`csrc/tls_win.c`, `secur32` + `crypt32` + `ws2_32`);
    uses the Windows root certificate store (honouring `SSL_CERT_FILE` via an exclusive in-memory `HCERTCHAINENGINE`). Server `tls_listen` returns an explicit unsupported error on Windows Schannel.
  - **Linux**: the system OpenSSL 1.1.1, 3.x or 4.x (`csrc/tls_openssl.c`;
    default verify paths honouring `SSL_CERT_FILE` / `SSL_CERT_DIR`, `SSL_VERIFY_PEER`, host name / IP SAN check, TLS 1.2 minimum), **loaded at run time, never linked**: the file includes no OpenSSL header (it declares the 37 functions it calls, checked against the 1.1.1w / 3.0.0 / 3.5.10 / 4.0.0 / 4.1.1 headers, where they are type-compatible and the constants equal) and `[link.linux]` links only `dl`, so building — natively or cross with `zig cc` — needs no OpenSSL headers or libraries, and the program's `NEEDED` entries are glibc's own (`libc`, `libm`, `libpthread`, and `libdl.so.2` only for glibc < 2.34 targets;
    from 2.34 `-ldl` is an empty stub). The first call that needs TLS (`tls_connect*`, `tls_wrap_fd*`, `https_request`, `tls_preflight`, `tls_listen*`, `tls_version`) runs the loader once per process under `pthread_once` (concurrent first calls all wait for the same result;
    a failure is cached too): `dlopen` with `RTLD_NOW | RTLD_LOCAL` of the bare sonames `libssl.so.4`, `libssl.so.3`, `libssl.so.1.1`, in that order (newest first). The names are resolved by the system dynamic loader with its usual rules for a bare name: the calling object's `DT_RPATH` / `DT_RUNPATH`, `LD_LIBRARY_PATH` (ignored under `AT_SECURE`), `ld.so.cache`, the default directories;
    Pion adds no path and reads no variable of its own, and the executables `pionc` links carry neither `DT_RPATH` nor `DT_RUNPATH` unless the package asks for `rpaths` (`run_loader_e2e.sh` checks this with `readelf -d`). `RTLD_NOW` binds every reference inside `libssl` / `libcrypto` at `dlopen`, so a damaged candidate fails there and the next one is tried;
    `RTLD_LOCAL` keeps the newly loaded libraries' symbols from being used to resolve other objects' references (it does not isolate the libraries from symbols already in the global scope). For each candidate every function is `dlsym`ed from that one handle (a handle lookup searches the library and its dependencies, so the `ERR_*` / `X509_*` / `OpenSSL_*` functions come from the `libcrypto` of the same generation that `libssl` links), then `OpenSSL_version_num() >= 0x10101000` (1.1.1) is required;
    a candidate that fails to load, lacks a function or is older moves on to the next.
    No handle is ever `dlclose`d. The process-wide `SIGPIPE` disposition is set to ignore only once the library has loaded, so a program that falls back to plain I/O when TLS is unavailable keeps its own handler.
    One behaviour differs between the generations and is made uniform: OpenSSL 1.1.1 reports a TCP close without `close_notify` as `SSL_ERROR_SYSCALL` with no error;
    in the default configuration (no `SSL_OP_IGNORE_UNEXPECTED_EOF`) `tls_read*` reports such a close as an `Error`, as 3.x / 4.x do, not as a clean `Eof` (the message text differs by generation;
    on 1.1.1 hosts this changes what such a connection used to read). Without a usable library every one of those entries returns, before any name lookup or socket (`tls_wrap_fd` leaves `fd` open), `Err("TLS unavailable: no usable system OpenSSL 1.1.1 or newer (install it, e.g. Debian/Ubuntu libssl3, Fedora/RHEL openssl-libs); tried libssl.so.4: <reason>; libssl.so.3: <reason>; libssl.so.1.1: <reason>")` (`<reason>` is the `dlerror` text, `missing symbol <name>` or `version 0x… is older than the required 1.1.1 (0x10101000)`;
    the Pion entries pass a 512-byte buffer, so a long message is cut at its end, after the install hint), `tls_version()` returns `OpenSSL (unavailable: …)`, and `std/fetch` reports `https://` with `ErrorKind::Tls`;
    plain TCP and `http://` never touch OpenSSL and keep working.
    **Known limitation**: a statically linked program (musl or glibc, `-static` or `-static-pie`;
    detected as a main program without an ELF interpreter `PT_INTERP`, through `dl_iterate_phdr`) cannot load OpenSSL, and every TLS entry returns `Err("TLS unavailable: this program is statically linked and cannot load the system OpenSSL (libssl); build a dynamically linked glibc program to use TLS on Linux")`;
    such a program still builds and links.
    Tests: `std/tls/e2e/run_loader_e2e.sh <pionc>` (no `openssl/` header in the preprocessed backend, glibc-only `NEEDED` and no `DT_RPATH` / `DT_RUNPATH`, no `libssl` mapped by an `http://`-only run,
    fake `libssl.so.*` ahead on `LD_LIBRARY_PATH` that cannot load / lack `SSL_CTX_new` / report 1.1.0 including 8 racing first calls,
    every connecting entry and `std/fetch`'s `https://` path reporting the missing library against a refused port and an invalid fd, i.e. before any lookup or connect,
    a too-old `libssl.so.4` skipped for a next candidate the fixture provides, and a C harness: `SIGPIPE` kept while unavailable, ignored once loaded,
    the backend refusing non-bare IPv6 hosts when called directly, `-static` / `-static-pie` builds report the statically-linked error),
    `tests/e2e/cross_toolchain/run_e2e.sh` (with Zig on a Linux host: the probe built for `<host>-gnu.2.28` from Zig's own headers NEEDs only glibc's libraries and completes an `https://` request by loading the newer host's libssl;
    the `-musl` static build serves `http://` and fails `https://` with the statically-linked error) and `std/tls/e2e/run_verify_e2e.sh <pionc>` (every platform: an untrusted self-signed certificate, a wrong host name, an expired certificate (same root, key and request as the valid one), an IP address not in the certificate and a DNS name against an IP-only certificate are each rejected for that reason — OpenSSL `X509_V_ERR` 18–21 / 62 / 10 / 64, Apple SecTrust message, Schannel `CERT_E_*` policy status — while the valid DNS certificate, the IP-only one by `127.0.0.1` and `::1`, and a `cache.42` certificate through `tls_wrap_fd` are accepted (on Apple a SecTrust name-mismatch rejection is allowed as well;
    the summary line says which happened), and ambiguous numeric (including signed components), non-bare IPv6, empty and non-whitelisted-ASCII host names are refused before any connection).
  - **API**: `TlsConfig` (`verify_cert`, `connect_timeout_ms` — bounds TCP connect + TLS handshake from the call on: name resolution cannot be interrupted and may run past it, but the time it takes counts against it, `read_timeout_ms`, `write_timeout_ms`, `alpn : Array[String]` supporting 1..255-byte non-empty ASCII protocol IDs without `,` or NUL and total RFC 7301 wire length `sum(1 + len) <= 65,535` bytes enforced identically in Pion and all four C backends, `tls_config_default()`), `tls_connect_with(w, host, port, cfg) -> Result[TlsConn, String]`, `tls_connect(w, host, port, verify_cert) -> Result[TlsConn, String]` (full DNS + IPv4/IPv6 resolution, SNI, hostname/IP SAN verification, TLS 1.2 minimum;
    every entry that connects or handshakes (`tls_connect`, `tls_connect_with`, `tls_wrap_fd`, `tls_wrap_fd_with`, `https_request`) first runs one preflight, before any name lookup, socket or use of the caller's fd: the host check, then the configuration (ALPN), then the backend's readiness (`TLS unavailable: …` when the system library or framework cannot be loaded);
    `tls_preflight(host, cfg) -> Result[Unit, TlsPreflightError]` (`Host(String)` / `Config(String)` / `Unavailable(String)`, `message()`) is that preflight for a caller that connects the socket itself.
    The host check, the same on all backends (index loops, no allocation): an empty host is refused (`tls_wrap_fd*` allow it only with `verify_cert = false`;
    the C backends also refuse verification without a host on their own, whoever calls them);
    a NUL, other control character, space or DEL is refused (the backends receive a C string);
    a host containing `:` must be a bare IPv6 address — up to eight groups of 1–4 hex digits, at most one `::`, optionally ending in a canonical dotted-quad IPv4 address (`::1`, `fe80::1`, `::ffff:127.0.0.1`) — a stricter syntax than any backend's `inet_pton`, so what passes is read as an IP address by every backend (checked by a differential test against glibc, Darwin and Bionic `inet_pton`;
    on Windows only by the fixed CI cases), while anything else with `:` (a zone id `fe80::1%lo`, brackets `[::1]`, a port `localhost:443`, `::ffff:127.1`) fails with `Err("unsupported IPv6 host `<host>`: give the bare address (no brackets, zone id or port)")` (the Linux backend refuses such a string too when called directly, instead of treating it as a DNS name);
    in a host without `:` the ASCII characters must be letters, digits, `.`, `-` or `_` (`Err("host name contains `<c>`: …")` names the first other one, e.g. `+`, `/`, `@`, `%`;
    bytes above 0x7f are passed on unchanged);
    a numeric-address candidate — every label, ignoring one trailing dot and one optional leading `-` per label, is decimal digits or `0x` / `0X` followed by zero or more hex digits — must be canonical dotted-quad IPv4 (four decimal octets `0..255`, no leading zeros), otherwise (`127.1`, `0177.0.0.1`, `127.000.000.001`, `2130706433`, `0x7f.0.0.1`, `127.0.0.1.`, `1.2.3.4.5`, `127.-0.0.1`) it fails with `Err("ambiguous numeric host name `<host>`: …")`, because a resolver (`getaddrinfo` / `inet_aton`) may connect such a name to an IP address while it would be verified as a DNS name;
    which kind of identity is checked is decided by these rules and the backends' `inet_pton`, never by the TLS library: only a string that passes the IP syntax is verified against IP SANs (Linux: `X509_VERIFY_PARAM_set1_ip_asc`) and every other host through a DNS-only interface (Linux: `X509_VERIFY_PARAM_set1_host`;
    the backend never calls `SSL_set1_host`, which lets OpenSSL decide with its own, version-dependent address parser — `run_loader_e2e.sh` checks the binary does not reference it), so the host that passes all of this is verified as a DNS name (e.g. `localhost`, `cache.42`, `0x7f.example`, `my-host.internal`, `_dmarc.example.com`;
    Apple's SecTrust has been seen to reject `cache.42` itself as a name mismatch). `tls_listen*` refuses a NUL in the bind address or the certificate / key paths;
    on OpenSSL, Schannel and Android the TCP connect — after that host check, so a refused host never costs a connection — is `std/dial`'s `tcp_connect_timeout` — Happy Eyeballs over every resolved address — followed by `tls_wrap_fd_with` with what the connect left of `connect_timeout_ms` (at least 1 ms), so `std/tls` depends on `std/dial`;
    on Apple platforms (`tls_prefers_native_connect()`) Network.framework does the whole connect.
    Visible change from the earlier per-backend connect: a TCP or name-resolution failure there now reads like `dial`'s message (`connect to <host>:<port> failed: <OS error>`, `connect to <host>:<port>: cannot resolve host: <resolver error>`, `connect to <host>:<port> timed out after <n> ms`, `connect: empty host or host with NUL`, `connect to <host>:<port>: invalid port`) instead of each backend's own text;
    handshake, certificate and ALPN errors are unchanged), `tls_check_host(host) -> Result[Unit, String]` (the host check on its own), `tls_wrap_fd(w, fd, host, verify_cert) -> Result[TlsConn, String]` (in-place client TLS upgrade of an existing TCP socket, e.g. after HTTP `CONNECT` or `SOCKS5`;
    transfers `fd` ownership on `Ok`, leaves `fd` unclosed on `Err`), `tls_wrap_fd_with(w, fd, host, port, cfg) -> Result[TlsConn, String]` (the same with a `TlsConfig`: `connect_timeout_ms > 0` bounds the handshake — an `Err` containing `timed out` past it — `alpn` is offered, `verify_cert` as `tls_connect_with`, read / write timeouts set once connected;
    `port` (`<= 0` unknown) keys the Android session cache and appears in errors;
    C `pion_tls_wrap_fd_ex`, passed through to each backend's existing handshake (OpenSSL non-blocking `SSL_connect` + `poll`, Schannel non-blocking + `select`, Android `SSLEngine` + `poll`, Apple the loopback relay with the Network.framework handshake wait);
    on `Err` the socket is the caller's, never closed or shut down, in the state it was passed in: OpenSSL, Android and Apple restore its saved file status flags (`O_NONBLOCK`), Schannel, which cannot read a socket's blocking mode, hands it back blocking once it has switched it (a wrap refused by the preflight never touches the fd);
    the read / write timeouts are set once connected and never fail the wrap;
    Apple's relay runs both its sockets non-blocking (`send` with `MSG_DONTWAIT` can still block on Darwin) and waits with `poll` together with its wake pipe, so a peer that never reads cannot hold the wrap past its deadline), `tls_prefers_native_connect() -> Bool` (`true` for the Apple backend, whose `tls_connect_with` connects through Network.framework while `tls_wrap_fd*` relay through a loopback thread;
    callers that can choose prefer `tls_connect_with` there), `tls_set_timeout(w, conn, read_timeout_ms, write_timeout_ms)`, `tls_write`, `tls_write_bytes`, `tls_write_imm_bytes`, `tls_write_bytes_view`, `tls_write_imm_bytes_view` (bounded 64 KiB scratch buffer sharing a single monotonic `write_timeout_ms` deadline per call), `tls_read_bytes_result(w, conn, max_bytes, timeout_ms) -> TlsReadResult` (`Data(Bytes)` / `Eof` / `Timeout` / `Woken` / `Error(String)` — readiness-driven total deadline keeping the connection reusable after `Timeout` or `Woken`, sticky clean `Eof`, and `Error` on TCP EOF without `close_notify` on OpenSSL, Schannel and Android;
    Apple `Network.framework` can report an abrupt FIN as `is_complete=true, error=NULL`, which is returned as `Eof`), `tls_read_result(w, conn, max_bytes, timeout_ms) -> TlsTextReadResult`, `tls_read`, `tls_read_bytes`, `TlsWaker` (`Send` cross-thread wakeup handle;
    `tls_waker(conn) -> TlsWaker`, `tls_waker_wake(w, waker) -> Bool`, `tls_wake(w, conn) -> Bool` — interrupts a blocked or upcoming `tls_read*` with `Woken` via Linux/Android `eventfd` (`EFD_NONBLOCK | EFD_CLOEXEC`, POSIX `pipe` fallback on non-Linux Host-JVM) / Apple `pthread_cond` / Windows `WSAEventSelect` + `WSAEVENT` without closing or corrupting the TLS session or interrupting `tls_write*`;
    checked at `tls_read*` entry before draining buffered/socket bytes as well as during waits so continuous inbound streams cannot starve outbound wakeups while losing zero bytes;
    synchronized via a global generation-tagged wake registry against concurrent `tls_close` so `TlsWaker` requires no manual close, cannot UAF/ABA, and `tls_waker(conn)` preserves `conn`'s unique ownership for `move conn` into `spawn`;
    per-connection wake footprint is `+1` fd on Linux/Android, `+0` fds on macOS/iOS, and `+2` `WSAEVENT` handles + `WSAEventSelect` on Windows;
    `tls_last_io_error(w, conn, msg) -> Option[ioerr::IoError]` reads a classified transport cause from the last backend read or write on that connection, before the next such call clears it.
    The cause carries the native code when available (POSIX, Winsock or Network.framework) and code zero for truncation.
    A clean EOF, timeout, wake or TLS protocol alert has no transport cause.
    **single-owner I/O contract**: `TlsConn` is intentionally non-`Send`, and `tls_read*` / `tls_write*` / `tls_last_io_error` / `tls_set_timeout` / `tls_close` must not be called concurrently on the same `TlsConn`), idempotent `tls_close` (`tls_is_closed`), `tls_protocol`, `tls_cipher`, `tls_alpn` (up to 255 bytes on OpenSSL/Schannel/Android;
    Apple `Network.framework`'s `sec_protocol_metadata` internally caps reported ALPN names at 127 bytes even though all 255 bytes are sent on the wire), `tls_version`, `tls_android_set_jvm(jvm : Ptr)` (process-global `JavaVM *` registration for Android `[link.android]` — call from `JNI_OnLoad` or host startup before any TLS call when `invar_android_vm` is absent;
    pass `ptr_null()` to clear before JVM teardown;
    non-Android targets no-op), `is_ipv4_literal`, and streaming O(N) `https_request` (Content-Length & incremental chunked framing,
    returning immediately on malformed chunks) on top of `std/http`. Server: `tls_listen_with_alpn(w, host, port, cert_pem, key_pem, alpn) -> Result[TlsListener, String]`,
    `tls_listen(w, host, port, cert_pem, key_pem) -> Result[TlsListener, String]`, `tls_accept(w, listener) -> Result[TlsConn, String]` (client SNI in `conn.host`),
    idempotent `tls_listener_close` (`tls_listener_is_closed`), streaming O(N) `tls_read_http_request`, `tls_write_http_response`. `std/tls/e2e/run_e2e.sh <pionc>` exercises loopback TLS 1.3/1.2 handshakes,
    hostname rejection, a table of nine bad host names × every connecting entry and `tls_preflight` (the same error as `tls_check_host`, against fd `-1` and port `1`;
    the script fails when the table, or the loader probe's, misses a public function with a `host` parameter), the C wrap called directly with an empty host, a wrap whose peer never reads (send buffer full) ending at its deadline with the fd the caller's, `tls_wrap_fd` + `Bytes`/`ImmBytes`/`BytesView` I/O, full-length 255-byte ALPN negotiation, deterministic gated read timeouts + reuse + `timeout_ms=-1` override, cross-thread `TlsWaker` (pre-armed coalesced wake, blocked infinite-read wake, session reuse, concurrent wake/close stress), sticky `close_notify` EOF, idempotent double-close, and streaming O(N) Content-Length & chunked `https_request`;
    `std/tls/e2e/run_server_e2e.sh <pionc>` drives `examples/https_server` (4 concurrent verified clients, cert/key error paths, server-side ALPN + double listener close, Python `ssl` + `curl` clients, exact `/stats`).
- **`std/fetch`**: blocking HTTP/1.1 and HTTPS client for CLIs in pure Pion over `std/http` (`parse_response_head`, `ChunkedDecoder`), `std/tls` (`tls_preflight`, `tls_connect_with`, `tls_wrap_fd_with`), `std/net` (`Poller`), `std/dial` (`tcp_connect_timeout`) and `std/fs` (`create_new`, `write_all` and `close` for the download;
  linked only by `download`);
  `libpionrt.a` `+0 B`, and its only C (`csrc/sysproxy.c`, the system proxy reader) is kept only by programs that call `use_system_proxy` or `resolve_system_proxy` (semantics after Rust `ureq` / Go `net/http.Client`,
  proxy environment after curl). Every call with effects takes `World` first and fails with `FetchError { kind : ErrorKind, message : String, cause : Option[ioerr::IoError] }` (`message` never contains a URL password). `cause` is the system error behind a failure that came from a system call (Rust `ureq::Error::Io`,
  Go `errors.As`), so callers tell "connection refused" from "no such host" from "disk full" without parsing `message`: it is set for the plain TCP connect to the origin or the proxy (plain `http`,
  and `https` except on Apple platforms: `Connect` / `Proxy` with the `std/dial` kind — `ConnectionRefused`, `HostNotFound`, `HostLookupTemporary`, `NetworkUnreachable`, ...;
  `ConnectTimeout` with `TimedOut`) and for creating, writing, closing and finally renaming the download file (`Io` with the `std/fs` kind — `NotFound`, `NotADirectory`, `PermissionDenied`, `StorageFull`, ...). An `https` request first runs `tls::tls_preflight` with its host and TLS settings, before any name lookup or connection: a host `std/tls` would refuse (an ambiguous numeric name such as `127.1`, a zone id, brackets, a control character) is `InvalidUrl`, a bad TLS configuration `InvalidRequest`, a TLS backend that cannot be loaded `Tls`.
  After a successful TLS handshake, a classified transport failure on a read or write is `Io` with its `IoError`, for example `ConnectionReset`, `BrokenPipe` or `UnexpectedEof`.
  Handshake, certificate and TLS protocol alert failures are `Tls` with no cause.
  The cause is `None` for HTTP protocol, redirect, validation and request-budget failures, for direct `https` connects on Apple platforms (made inside Network.framework through `tls_connect_with`, which reports text only), for plain-socket read / write / poll failures (the runtime socket calls report no error number). `message` already carries the cause's text, except for the connect timeouts (`ConnectTimeout`, or `Timeout` when the total budget ran out first), whose `message` names the budget that ran out (`... not connected within <n> ms`) while the cause holds what the connect saw (`connect to ... timed out after <n> ms`);
  a `FetchError` rebuilt from another (a proxy connect timeout lifted into the `CONNECT` budget, a malformed `CONNECT` answer turned into `Proxy`) keeps its `cause`;
  `to_string` prints `message` once;
  `cause_kind(e) -> Option[ioerr::ErrorKind]` reads it.
  `FetchError::to_string` gives `fetch <kind>: <message>` and is an `#into` conversion, so `?` works in functions returning `Result[_, String]`. A second `#into`, `FetchError::to_io_error -> ioerr::IoError` (Rust ureq's `From<ureq::Error> for io::Error`), lets `?` lift it into a function returning `Result[_, ioerr::IoError]` next to `std/fs` / `std/os` calls: kind and code from `cause` when present, else `TimedOut` for the three timeouts and `Other` (code `0`) for the rest, `message` always the full `to_string` text.
  It is lossy — the fetch kind and HTTP details survive only in the message — so callers that branch on HTTP semantics stay on `FetchError`. `ErrorKind` (`#derive(Eq)`;
  `kind_name` gives the stable snake_case name, the same style as `ioerr::kind_name`: `invalid_url`, `connect_timeout`, `read_timeout`, `too_many_redirects`, ...;
  `to_string` uses it): `InvalidUrl`, `InvalidHeader`, `InvalidRequest`, `Connect` (resolve / refused), `ConnectTimeout`, `Timeout` (total), `ReadTimeout` (idle), `Tls`, `Proxy`, `TooManyRedirects`, `RedirectLoop`, `BodyTooLarge`, `Protocol` (malformed or truncated response), `Io`, `Aborted` (a `send_stream` / `send_stream_head` callback's `Err`, or a cancelled `Abort`), `HttpNotAllowed` (a plain `http://` URL or redirect without `allow_http`);
  `is_timeout(e)` is true for the three timeouts.
  - **URLs** (`Url { scheme, host, port, target, username, password, has_userinfo }`;
    pure, `Result[_, String]`): `parse_url(s)` accepts absolute `http://` / `https://` URLs (scheme case-insensitive) with a host name (`[A-Za-z0-9._-]`, lowercased), dotted IPv4 or bracketed IPv6 literal (stored without brackets), optional port `1..65535` (default 80 / 443), path and query (`target`, at least `/`;
    bytes outside printable ASCII and ``"<>\^`{|}`` percent-encoded) and percent-decoded userinfo;
    the fragment is dropped;
    spaces and control bytes anywhere (CR, LF, NUL, ...) and other schemes are errors, and error messages never echo the userinfo.
    `resolve_url(base, location)` resolves a `Location` value per RFC 3986 §5.2 (absolute `http(s)` URLs, `//authority`, absolute and relative paths with `remove_dot_segments`, `?query`, empty), rejects control bytes anywhere in the value (leading and trailing CR / LF included;
    only surrounding SP / HTAB are trimmed) and other schemes, percent-encodes spaces and never carries `base`'s userinfo.
    `url_to_string` / `url_origin` / `url_host_header` (`host[:port]`, the port only when not the default, IPv6 bracketed) omit userinfo;
    `same_origin(a, b)` compares scheme, host and port.
  - **Headers** (`Headers`;
    pure): an ordered list keeping the case names were added or received with.
    `headers_new`, `headers_add(h, name, value) -> Result[Unit, String]` (the name must be an RFC 9110 `token`;
    values with CR, LF, NUL or any control byte other than HTAB are rejected, so a header can never split the request;
    surrounding SP/HTAB is trimmed), `headers_set` (replaces every same-name entry), `headers_remove`, `headers_get` (first value, ASCII case-insensitive), `headers_get_all` (every value in order), `headers_has`, `headers_len` / `headers_name_at` / `headers_value_at`, `headers_clone`, `check_header`, `name_eq`. The lists are private (`priv`): every entry went through `check_header` when it was added, so `send` does not check the headers again.
  - **Requests**: `request(method, url) -> Request` has the same defaults as `get`: `http://` and `https://`, up to `DEFAULT_MAX_REDIRECTS` (10, Go's limit) redirects followed, the proxy environment read.
    **`minimal(method, url)`** is not an alias of it: `https://` only, a `3xx` returned as the response, a direct connection whatever the proxy environment says — for programs that care about size.
    `Request` is a mutable object and each path is switched by a call that changes it in place and registers (or drops) its code as a function value, so a program that starts from `minimal` and never turns a path on links none of its code (the proxy, redirect and plain-socket code, and the stream and file sinks of `send_stream` / `send_stream_head` / `download`;
    `std/fetch/size/check_size.py` gates it, including that no `std/fs` code is linked without `download`): **`allow_http(req)`** allows plain `http://` (without it a plain URL, or a redirect to one, is `HttpNotAllowed` before any connection, its message naming `fetch::allow_http(req)`);
    **`follow_redirects(req, max)`** follows up to `max` redirects (a negative `max` is `InvalidRequest` at `send`), **`no_redirects(req)`** returns `3xx` responses;
    **`use_env_proxy(req)`** reads the proxy environment, **`use_system_proxy(req)`** the environment and then the operating system's settings, **`resolve_system_proxy(w, url)`** returns that selection without opening a connection, **`set_proxy(req, url)`** always uses that proxy, **`no_proxy(req)`** connects directly;
    **`accept_gzip(req, max)`** asks for gzip and decodes it (see **Content codings**);
    **`set_abort(req, a)`** lets another thread cancel the request, **`clear_abort(req)`** detaches it (see **Cancellation**).
    A redirect from `https` to `http` is followed when `http://` is allowed (as `request` does), with no downgrade check.
    Other mutable fields: `method`, `url`, `headers`, `body : Bytes`, `connect_timeout_ms`, `timeout_ms`, `read_timeout_ms` (all `0` = none), `tls : tls::TlsConfig` (only `verify_cert` is used, default `true`;
    no ALPN is offered because the client speaks HTTP/1.1 only;
    its timeouts are ignored in favour of the request's) and `max_body_bytes : Int64 = 64 MiB` (`DEFAULT_MAX_BODY_BYTES`). `set_header`, `set_body`, `set_body_string`, `bearer(token)`, `set_bearer`, `set_basic_auth` (`Result[Unit, FetchError]` where they validate). Sending validates the method (`token`), the URL and every header;
    `Content-Length`, `Transfer-Encoding`, `Connection`, `Proxy-Connection`, `Keep-Alive`, `TE`, `Upgrade`, `Trailer` and `Proxy-Authorization` (proxy credentials go in the proxy URL) are written by the client and setting them is `InvalidHeader`, as is more than one `Host` (a caller may set one to override the URL's). The request is `METHOD target HTTP/1.1`, `Host` (unless the caller set one), the caller's headers in order, `User-Agent: pion-fetch/0.1` and `Accept: */*` unless set, `Content-Length` when the body is non-empty or the method is `POST` / `PUT` / `PATCH`, and `Connection: close`: one request per connection, and no `Accept-Encoding` unless the caller or `accept_gzip` added one (see **Content codings**).
    URL userinfo becomes `Authorization: Basic base64(user:password)` unless the caller set `Authorization`. `format_request_head_impl` is the pure formatter.
  - **Responses**: `Response { status, status_text, headers : Headers, body : Bytes, url, redirects, received : Int64 }`: `headers` keep wire order, case and repeated fields (`Set-Cookie`);
    `url` is the final URL without userinfo;
    `received` counts body bytes, also when they went to a callback or a file.
    `header(resp, name)`, `text(resp)`, `content_length(resp) -> Int64` (`-1` when absent or malformed). Interim `1xx` responses before the final one are skipped, at most `16` of them (`101`, or more interim responses, is `Protocol`). Body length per RFC 9112 §6.3: none for `HEAD`, `1xx`, `204` and `304`;
    with `Transfer-Encoding` whose last coding is `chunked` the body is de-chunked (other codings: read until close) and `Content-Length` is ignored;
    otherwise `Content-Length` (every value, comma lists included, must agree;
    conflicting or non-decimal values are `Protocol`, so the client cannot be desynchronized), else the body runs until the server closes.
    A head longer than `MAX_HEAD_BYTES` (256 KiB, however its bytes are split across reads;
    each read is scanned once), obsolete line folding, a bad status or header line, a truncated head or body and malformed chunked framing are `Protocol` errors.
  - **Redirects** (`follow_redirects`): `301` / `302` / `303` turn a method other than `GET` / `HEAD` into `GET` and drop the body (and `Content-Type` / `Content-Encoding`);
    `307` / `308` keep method and body.
    A redirect to another origin (scheme, host or port) drops `Authorization` (including one made from URL userinfo), `Proxy-Authorization`, `Cookie`, `Cookie2`, `WWW-Authenticate` and a caller `Host`. More than `max_redirects` is `TooManyRedirects` (`stopped after N redirects`);
    a redirect to a `(method, URL)` pair already requested in this exchange is `RedirectLoop`;
    a `Location` that does not resolve or names another scheme is `Protocol`. From `minimal`, or after `no_redirects`, the `3xx` response is returned.
  - **Timeouts**: `connect_timeout_ms` bounds the TCP connect (`tcp_connect_timeout`) plus, for direct `https`, the TLS handshake (`TlsConfig.connect_timeout_ms`),
    and through a proxy for `https` the TCP connect to the proxy, the `CONNECT` request, the proxy's answer (interim `1xx` answers skipped,
    at most 16) and the TLS handshake inside the tunnel: `ConnectTimeout`. `timeout_ms` bounds the whole exchange including redirects, connects,
    writes and the body: `Timeout` (whichever of the two expires first names the error). `read_timeout_ms` bounds every wait for the next response bytes: `ReadTimeout`. Plain sockets wait through a `Poller` (`kqueue` / `epoll` / `WSAPoll`),
    TLS reads through per-call `tls_read_bytes_result` timeouts, TLS writes through `tls_set_timeout`. Connect path: plain `http`,
    proxies and direct `https` all connect through `std/dial` (`tcp_connect_timeout`: Happy Eyeballs over every resolved address under the shared deadline, the first address's failure in interleaved order when all fail),
    so TCP and name-resolution failures are `Connect` (`Proxy` for the proxy) with their `cause`;
    `https` then handshakes over that socket with `tls_wrap_fd_with`, bounded by what is left of the connect budget (past it `ConnectTimeout`, or `Timeout` when the total timeout was the bound;
    no `cause`), and every other handshake failure — certificate, protocol, a peer answering with garbage or hanging up — is `Tls` with no `cause`, the socket closed.
    Exception: where the TLS backend connects through the platform itself (`tls_prefers_native_connect()`: Apple Network.framework, whose `tls_wrap_fd*` would need a loopback relay thread per connection and lose Happy Eyeballs and the system's VPN / proxy routing), direct `https` keeps `tls_connect_with`;
    its connect failures are classified from the message (Network.framework POSIX and DNS error domains `domain=1` / `domain=2` and its waiting state are `Connect`, everything else `Tls`), and the `cause` comes from the Network.framework code in the message (`nw_connect_cause`: POSIX domain 1 by Darwin `errno`, `ECONNREFUSED` `ConnectionRefused`, `ETIMEDOUT` `TimedOut`, `ENETDOWN` / `ENETUNREACH` `NetworkUnreachable`, `EHOSTDOWN` / `EHOSTUNREACH` `HostUnreachable`, ...;
    DNS domain 2 by `DNSServiceErrorType`, `NoSuchName` / `NoSuchRecord` `HostNotFound`, `PolicyDenied` / `NotPermitted` `PermissionDenied`, any other resolver failure `HostLookupTemporary`;
    the waiting state without an error has none). Known limit: name resolution (`getaddrinfo`) cannot be interrupted, so it may run past `connect_timeout_ms`, though its time counts against it (interrupting it needs a resolver thread or a platform asynchronous resolver).
  - **Proxies** (`use_env_proxy` / `set_proxy(req, url)` / `no_proxy`): `use_env_proxy` reads, like curl, `https_proxy` / `HTTPS_PROXY` for `https` URLs and `http_proxy` / `HTTP_PROXY` for `http` URLs, then `all_proxy` / `ALL_PROXY` (the lowercase name wins when set at all;
    a variable set to an empty value disables that proxy — no fallback to the other case or to `all_proxy` — and an empty `no_proxy` exempts nothing;
    unlike curl, which never reads uppercase `HTTP_PROXY`, uppercase `HTTP_PROXY` is read as in Go and ignored only while `REQUEST_METHOD` is set, Go's CGI "httpoxy" guard), and `no_proxy` / `NO_PROXY` exempts hosts (`no_proxy_matches`: `*`, comma-separated names matching the host and its subdomains with a leading `.` ignored, IP literals and IPv4 / IPv6 CIDR ranges, case-insensitive, no automatic `localhost` exemption, as in curl).
    `parse_proxy_url` accepts `http://`, `https://`, `socks5://` and `socks5h://`, with HTTP as the default scheme and 1080 as the default port except for HTTPS proxies (443).
    HTTP origins use an absolute-form target with either kind of HTTP proxy, with the HTTPS proxy connection secured by TLS and verified against the proxy host.
    An HTTPS origin through an HTTP proxy sends `CONNECT host:port` and runs TLS over the tunnel, verified against the origin.
    A non-2xx CONNECT response or an HTTPS origin through an HTTPS proxy is a `Proxy` error. The latter requires TLS inside TLS, while `tls_wrap_fd_with` accepts a raw TCP socket.
    HTTP proxy URL userinfo supplies `Proxy-Authorization: Basic ...`.
    SOCKS5 follows RFC 1928 and supports RFC 1929 username/password authentication when the proxy URL carries userinfo.
    Both SOCKS schemes send IP literals as addresses and pass domain names to the proxy for resolution.
    They send an origin-form HTTP request or start origin TLS after CONNECT, sharing the connect deadline across TCP, SOCKS negotiation and TLS.
    `proxy_from_env_impl(url, env)` is the pure selection, used with `env_get`.
    **`use_system_proxy(req)`** obeys the environment whenever it speaks for the URL (a proxy variable for its scheme or `all_proxy` set, an empty one meaning a direct connection, or `no_proxy` exempting the host) and only otherwise reads the operating system's manual settings at each `send`:
    macOS the enabled HTTP / HTTPS / SOCKS proxies of `CFNetworkCopySystemProxySettings` with `ExceptionsList` and `ExcludeSimpleHostnames`, Windows `WinHttpGetIEProxyConfigForCurrentUser` (falling back to `WinHttpGetDefaultProxyConfiguration`, named proxy only, when the current user's IE proxy configuration cannot be read, such as in a Windows service without a user profile), and on Linux, Android and the rest none (a direct connection).
    Windows automatic configuration: without a user proxy but with "Automatically detect settings" (WPAD: DHCP and DNS) or a setup script address (PAC) on, the script is asked for the request's origin (`scheme://host[:port]/`, never the path or query) through the asynchronous `WinHttpCreateProxyResolver` / `WinHttpGetProxyForUrlEx` / `WinHttpGetProxyResult`, waited for in steps of at most 25 ms that check the request's `Abort` and total timeout (`sysproxy_await`), for at most 5 s;
    `sysproxy_pac_pick` uses the first usable entry in script order.
    `PROXY` and `HTTP` use an HTTP proxy, `HTTPS` uses an HTTPS proxy, `SOCKS` and `SOCKS5` use a SOCKS5h proxy, and `DIRECT` uses a direct connection.
    Unknown types and malformed entries are skipped.
    When the lookup is unavailable (no such export), fails or takes longer, a direct connection applies (fail-open).
    A request cancelled or out of time during the lookup fails with `Aborted` / `Timeout` at once: the lookup is cancelled by closing its resolver handle without waiting, the lookup's state being owned by the caller and by the resolver until its `HANDLE_CLOSING` notification, whichever lets go last freeing it.
    macOS automatic configuration is not evaluated.
    `csrc/sysproxy.c` loads CFNetwork / CoreFoundation with `dlopen` by absolute path (once) and `winhttp.dll` with `LoadLibraryExW` from System32 (once, kept for the process's life, every function through `GetProcAddress`, every buffer it returned `GlobalFree`'d or `WinHttpFreeProxyResult`'d), so no framework or library is linked, and returns the settings as one text, `<proxy list>\n<bypass list>` in WinHTTP syntax, or `!<PAC list>\n` for an automatic configuration answer, parsed in pure Pion:
    `parse_winhttp_proxy_list(list, scheme)` takes entries separated by semicolons or blanks.
    A matching `http=` or `https=` entry wins over a bare endpoint, with `socks=` as the fallback.
    HTTP entries and bare endpoints default to HTTP on port 80 and keep an explicit `http://` or `https://` scheme, while `socks=` supplies a `socks5h://` URL with port 1080 by default.
    `sysproxy_bypass_matches(bypass, host)` takes entries separated by `;`, `,` or blanks: `<local>` (a name without a dot, not an IP literal), patterns with `*` (`*.example.com` matches its subdomains only), `.example.com` (the name and its subdomains), IPv4 / IPv6 CIDR ranges (a short IPv4 network such as macOS's `169.254/16` padded with zeros) and exact names;
    `resolve_system_proxy(w, url) -> Result[Option[Url], FetchError]` applies the same selection, including the 5 s automatic-configuration cap.
    It returns `Ok(Some(proxy))` or `Ok(None)` for a direct connection and reports malformed origin URLs as `InvalidUrl`.
    `system_proxy_impl(url, settings)` and `proxy_from_system_impl(url, env, system)` are the pure selections.
  - **Streaming**: `send(w, req)` reads the body into memory up to `max_body_bytes`, and never more than 2,147,483,631 bytes, what a body in memory can hold (a larger `Content-Length` fails before reading, a chunked or until-close body as soon as it passes the cap: `BodyTooLarge`;
    `accept_gzip`'s `max` is held to the same bound for a body decoded into memory). `send_stream(w, req, on_chunk : (Bytes) -> Result[Unit, String])` hands the final body over in pieces of at most 64 KiB (`body` stays empty;
    an `Err` from `on_chunk` stops the transfer with `Aborted` carrying its message).
    `send_stream_head(w, req, on_head : (ResponseHead) -> Result[Unit, String], on_chunk)` is `send_stream` that first calls `on_head` once with the final response's head: after the redirects were followed, the head parsed and its framing checked, before any body byte reaches `on_chunk` (a `3xx` that is followed gets no call).
    `ResponseHead` holds `status`, `status_text`, `headers` (the `Headers` of `Response`, for `header` / `headers_get_all`), `url` (after redirects, without userinfo), `redirects` and `content_length`: the body's length on the connection, `-1` when unknown (chunked or until close), `0` without a body (`HEAD`, `204`, `304`);
    with `accept_gzip` it is the encoded length, as is `Response.received`, while the pieces are decoded.
    An `Err` from `on_head` ends the exchange before the body is read (`on_chunk` never called, the connection closed): `Aborted` carrying its message;
    a request whose `Abort` was cancelled before (or while `on_head` ran) is `Aborted` without a piece, and `on_head` is not called if it was cancelled before.
    A body that fails later (cut short, refused for its coding by `request()` at its first byte) fails after `on_head` saw the head, so a resumed download keeps `ETag`, `Content-Range` and `content_length` for its next attempt.
    The head goes through a function value the call registers on a copy of the request, so a program that does not call `send_stream_head` links none of it.
    `download(w, req, path, on_progress : (Int64, Int64) -> Unit)` touches the target directory only once the request is valid and a 2xx final head arrived: it then creates the temporary `<path>.fetch-<n>.part` with `fs::create_new` (`O_CREAT | O_EXCL` / `CREATE_NEW`: never an existing file or a symlink's target;
    mode `0o666` under the umask), gathers the body in one fixed 64 KiB buffer and writes it in 64 KiB writes, calls `on_progress(received, total)` after every piece (`total = -1` without `Content-Length`), and after the whole body closes the temporary and renames it over `path`.
    That is atomic replacement, not durability: `path` never holds part of a body, but nothing is flushed to the device (no `fsync`, like curl or Go's `http.Get` + `io.Copy`);
    a caller that needs the file to survive a power loss syncs it after the download.
    Creating, writing or closing the temporary fails with `Io` and the `std/fs` cause, the rename with `Io` and no cause (the runtime `fs_rename` reports no system error);
    on any error `path` is untouched and the temporary file is removed (a failure to remove it is not reported);
    for a non-2xx final status (or an invalid request) nothing is created and the capped body is returned in `body` (an invalid request fails with its own kind, not `Io`). Memory stays bounded: a 100 MiB plain-HTTP download peaks at about 2.4 MiB RSS on Linux x86_64 (a `hello` is 1.7 MiB);
    over HTTPS the TLS library's own buffers come on top (OpenSSL: about 9.3 MiB in all;
    macOS Network.framework: about 24 MiB). `std/fetch/e2e` checks a bound with client and server in one process.
  - **Content codings**: `std/fetch` decodes a body only after **`accept_gzip(req, max) -> Result[Unit, FetchError]`**, the one switch, which a program that never calls it does not link (`std/fetch/size/check_size.py` gates the decoder's absence, and `import "fetch"` alone adds `+0 B`).
    Without it, `request()` (and so `get` / `post_json`) refuses a final `2xx` response whose `Content-Encoding` fields hold a coding name (any name but blanks and commas, `identity` included, which RFC 9110 says is not to be used there) when the request had no `Accept-Encoding` header of its own: `Protocol` at the first body byte, before any byte is handed over (a known `Content-Length` over `send`'s `max_body_bytes` is `BodyTooLarge` first, when the sink is opened) (`send_stream` calls `on_chunk` never, `download` removes its temporary and leaves `path` untouched), the message naming the value, `fetch::accept_gzip(req, max)` and the `Accept-Encoding` alternative.
    A body with no byte (`HEAD`, `204`, `304`, `Content-Length: 0`, an empty chunked or until-close body) succeeds;
    non-`2xx` responses pass as they came, so the status stays the answer.
    With an `Accept-Encoding` header of the caller's own the bytes are handed over as they came.
    `minimal()` neither refuses nor decodes: it hands every body over as it came, as before `accept_gzip` existed.
    `accept_gzip` fails with `InvalidRequest`, changing nothing, for a negative `max`, a request that has a `Range` header (a byte range of a gzip body cannot be decoded) or one that has an `Accept-Encoding` header (so a second call while that header is there);
    otherwise it adds `Accept-Encoding: gzip` to `req.headers` (`HEAD` included), so every request of a redirect chain carries it, and only the final response is decoded.
    The header decides only whether a call is refused: the decoder a call installs, with its `max`, stays when the header is removed (the request then sends no `Accept-Encoding` and a gzip answer is still decoded), and a new call after that replaces it with its own `max`.
    A `Range` header set after the call is the caller's error, reported only when a `2xx` answer comes gzip-coded (`Protocol`).
    A body whose `Content-Encoding` is exactly one field holding `gzip` or `x-gzip` (any case, surrounding blanks) is decoded as it arrives (RFC 1952 members one after another, each with its CRC-32 and length checked), whatever the status: `body`, the `send_stream` pieces (never empty, at most 64 KiB each) and the `download` file hold the decoded bytes, at most `max` of them (past it `BodyTooLarge`), while `send`'s `max_body_bytes` keeps counting the bytes received, also while they decode to nothing yet (long header fields, empty blocks or members: `read_body` checks the count as it reads, for every sink that has such a limit);
    `Response.headers` stay as they came, so their `Content-Encoding` / `Content-Length` describe the bytes on the connection, as do `received`, `max_body_bytes` and the `Content-Length` check of the framing, while `download`'s `on_progress` gets `total = -1` and the bytes on the connection received as of each decoded piece.
    A damaged gzip stream (its header CRC included when FHCRC is set, and dynamic Huffman codes zlib would refuse), one that ends before its trailer and data after its last member are `Protocol`, as are, for a `2xx` response, a gzip body that was not asked for (a `Range` set after the call) and any other or further coding, `accept_gzip` refusing what it does not decode also when an `Accept-Encoding` header was added after it (non-`2xx` responses with those pass as they came);
    `send_stream` may have handed over some decoded pieces before such an error.
    The decoder is pure Pion in `std/fetch`, written for size (canonical Huffman codes decoded a bit at a time, no tables at top level, a 32 KiB window, header fields skipped as they arrive so a peer sending a byte at a time costs no quadratic re-reading) and about 4–8 times slower than the registry's `flate`: it is meant for API-sized responses, and large data is better fetched with an `Accept-Encoding` of one's own and decoded with `flate`.
  - **Cancellation**: `abort_new() -> Abort` makes a handle (`Send`: an `AtomicInt` flag and a `Mutex` of the wakers of the waits blocked right now), `set_abort(req, a)` attaches it and `abort_cancel(w, a)` cancels, from any thread, every request using it (idempotent, any number of calls and threads);
    `abort_is_cancelled(a)` reads the flag without a lock.
    A cancelled request fails with `Aborted` (`request aborted`, no `cause`) at its next check: before connecting (each redirect included), before each read and write and each round of a plain-socket read or write, before and after each piece handed to `send_stream`'s callback or `download`'s file, at the end of the body, and between closing `download`'s file and renaming it into place (it removes its temporary instead);
    and at once out of a blocked TLS read or a blocked plain-socket poll.
    For each such wait the request binds a waker to the handle under its lock and reads the flag after it (a cancel either sees the waker or was seen first): the connection's `tls::TlsWaker` around a TLS read, a `net::WakeHandle` attached to the socket's `Poller` around a poll (opened for the wait, unbound under the lock, then detached and closed before the wait returns), so `abort_cancel` never wakes a closed or reused descriptor.
    Not interrupted: a TCP connect or TLS handshake in progress and a blocking TLS write, which end within their timeouts;
    whatever they return then (a connection, a refusal, a handshake or write error), the request is `Aborted` without a `cause`, the socket closed.
    A handle stays cancelled, so a request given it later fails before connecting;
    one handle may serve several requests at once.
    `set_abort` registers the waits as function values: a program that never calls it links none of the cancellation code (`std/fetch/size/check_size.py` gates their absence).
  - **Convenience**: `get(w, url)`, `post_json(w, url, json)` (`Content-Type: application/json`), both from `request`: plain HTTP, redirects (`DEFAULT_MAX_REDIRECTS`) and the proxy environment.
  - **Platforms**: macOS / iOS (Network.framework TLS), Linux / Android (OpenSSL / `SSLEngine`), Windows x86_64 / ARM64 (Schannel;
    MinGW and MSVC ABI);
    the platform limits of `std/tls` apply (for example Android rejects `verify_cert = false`). Not available on Wasm32 (it needs native sockets, `std/tls` and the `std/dial` C glue).
  - `std/fetch/e2e/run_e2e.sh <pionc>` runs every HTTP server inside the test process (origin, second origin for cross-origin redirects, forward proxy with `CONNECT`,
    TLS origin where the backend has a server side, silent socket for handshake timeouts), plus a Python helper for an IPv6 `[::1]` origin and a SYN-dropping full listener (Linux only),
    and checks Content-Length / chunked / until-close bodies, case-insensitive multi-value headers, `1xx`, every redirect code, loops, limits, cross-origin credential stripping,
    connect / total / read-idle timeouts, explicit / environment / `NO_PROXY` proxies and authenticated `CONNECT` tunnels (including an interim `100` before `200` and a proxy that never answers `CONNECT`,
    bounded by `connect_timeout_ms` alone), `Connect` (not `Tls`) for refused and unresolvable `https` hosts, `std/dial` directly, header / method / URL injection,
    thirteen malformed responses (a head that crosses 256 KiB in the read carrying its blank line, an interim-response flood included), a non-chunked `Transfer-Encoding` read until close, body caps,
    `send_stream`, downloads (failure atomicity, and nothing created for an invalid request or a non-2xx answer), bodies holding all 256 byte values compared byte for byte in memory,
    stream and file modes, credentials (URL password, `Authorization` value) absent from `Response.url` and every error text, and two 100 MiB downloads under a peak-RSS bound.
