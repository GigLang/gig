# Gig: a memory-safe runtime-less system language with coroutines

Think of Gig as taking the best from Zig, Rust, Go: it is Zig with Rust-style memory safety, but no lifetime annotations, and stackful coroutines (fibers) instead of `async`/`await` (like in Go, but with no runtime/garbage collector).

## TL;DR

Think of Gig as Zig with Rust-style memory safety, minus Rust's complexity. You keep Zig's simple, explicit style, compile-time code (`comptime`), and no garbage collector or runtime. Like Rust, the compiler catches use-after-move, dangling references, borrow-vs-mutation conflicts, forgotten cleanup and data races, and runs destructors for you. The differences from Rust are these:

- **No mutable references (`&mut`):** safe pointers (`&T` and `[]T`) are always read-only, and global `var` does not exist. Inside functions you can use checked local `var` bindings (`=`, `+=`, `while (c) : (step)`), fold expressions (`for (acc = 0; xs) |x| ...`), and array comprehensions (`for (xs) |x| ...`), while owned containers/handles (`unique T`) update via consume-and-return (`with(move s, .{ .f = s.f + 1 })`).
- **No lifetime annotations on references:** references are tied to lexical scopes called regions (`region r { ... }`, with optional `region(a, b.*)` return clauses when disambiguating multiple sources), and the compiler infers most of it.
- **Stackful coroutines instead of `async`/`await`:** concurrent tasks are fibers, each with its own stack, so any ordinary function can suspend. There are no `async` functions and no function colouring, and Zig's old `async`/`suspend`/`resume` syntax is removed. You write `scope { join .{ spawn a(), spawn b() } }` and no task can outlive its scope or borrow a mutable local `var`. Pass a threaded `std.Io` as `scope(io)` and the same code runs on OS threads.
- **Verified tail calls alongside loops & folds:** `tail return f(...)` is guaranteed not to grow the stack, complementing local `var` loops and stateful `for` folds.

It's early. The compiler is **100% self-hosted in pure Gig** (`src/**/*.gig`, 80 modules / ~110K lines), bootstrapped in ~5 seconds across 64 parallel ISO C11 shards using only a C compiler (`bootstrap.c` or `CMakeLists.txt`, with zero Zig or LLVM build dependency).

## Overview

**Gig** is a native, memory-safe systems programming language with **no garbage collector, no virtual machine, no mandatory scheduler, no global mutable state, and no mutable borrows (`mut`/`&mut`)**.

Gig's memory-safety and data-race guarantees apply to safe code. The compiler checks ownership, local `var` exclusivity, and borrowing statically. Some checks, including dynamic bounds and allocator identity, happen at runtime. All four optimization modes enable runtime safety checks by default. Safe callers also depend on the compiler, back ends and the implementations of `unsafe` operations, including those inside the standard library.

- **Checked Local `var`, Zero `&mut`, Zero Global `var`:** Container-level bindings are strictly `const` (`threadlocal` and global `var` are forbidden). Function-local `var` and `comptime var` require an initializer, reject unused mutability, and forbid assignment while any overlapping `&T` / `[]T` borrow or second name of an owned value is live.
- **Affine & Linear Ownership (`unique T`, `move`, `with`, `.must_consume`, `.wipe_on_drop`):** Uniquely owned values transfer ownership by `move` (use-after-move and borrowing unbound owned temporaries are compile errors). `with(move s, .{ .field = s.field + 1 })` evaluates update expressions before moving `s` (`F7`); container header options `struct(.must_consume, .wipe_on_drop, .unsafe_init, .unsafe_send, .unsafe_sync, ...)` (`F11`, `F14`) configure linear obligations, volatile stack-slot zeroing on drop, and concurrency contracts.
- **Deep Immutability (`freeze` / `frozen T`):** `freeze(move raw)` consumes a `unique` value and transitively removes write access across all reachable data; `frozen T` values are copyable, `Sync`, and auto-borrow to `&T` on method calls (`F10`).
- **Lexical Regions (`region name { ... }` & `region(a, b.*)`):** Implicit scope lifetimes plus named stack-first lexical arenas (`connection.dupe(u8, ...)`). Single-source functions coerce automatically to `region(...)`-annotated function pointers (`F12`), and any reference escaping its backing region or local stack frame is a compile error.
- **Structured Concurrency (`scope`, `spawn`, `join`):** Every spawned task belongs to a lexically enclosing `scope`: no task outlives its scope, task handles cannot escape it, and tasks cannot borrow mutable local `var`s. `join` accepts a single task handle, a tuple of handles (`join .{ spawn a(), spawn b() }`), or a `[N]Task(R)` array (`F6`, spawning all tasks before awaiting index `0`, without canceling on its own). Normal fallthrough or breaking to the `scope`'s own label (`scope blk: { break :blk v; }`) drains unjoined tasks; leaving past the scope (`try` error, `return`, or outer `break`/`continue`) cancels unfinished children first and then drains.
- **Comprehensions, Spreads, Folds, Tuple Types & Tail Calls:** Array-producing `for (a, b) |x, y| x + y` (`F1`), array literal spreads `.{ a, ..rest, ..@splat(0) }` (`F2`) and `"ab" ** 3`, stateful folds `for (acc = init; xs) |x| ...` (`F3`, supporting `unique` state), tuple type sugar `(A, B)` (`F9`), and $O(1)$-stack `tail return`.
- **Stackful `std.Io` & One-Shot Continuations:** Guard-page-protected `std.Io.fiber.FiberStack`, scheduler-free `contextSwitch`, `std.Io.reduceWaves`, and affine `unique Continuation` handles claimed atomically by at most one event (`ready`, `timeout`, or `canceled`).
- **Explicit `unsafe` Boundary:** Raw pointers (`*raw T`, `[*]raw T`), inline `asm`, pointer casts (including `@ptrCast(&var_place)` without `@constCast`, `U1`), `@memcpy`/`@memmove`/`@memset`, `@cVaArg`/`@cVaCopy`/`@cVaEnd`, `@ptrFromInt`/`@intFromPtr`, non-POD `@bitCast`, `undefined`, untagged unions, `@export`/`@extern`, and `unsafe fn` calls are strictly gated behind `unsafe { ... }`, `unsafe(expr)` (`F8`), or `unsafe fn`.

## Status & Documentation

Gig is early. The compiler is **100% self-hosted in pure Gig** (`src/**/*.gig`), bootstrapped directly from 64 parallel ISO C11 shards in `stage1/` using **only a C99/C11 compiler** (`bootstrap.c` or `CMakeLists.txt`, with zero host Zig or LLVM toolchain required) and verified by the pure-Gig parallel test harness (`test/gig/runner.gig`).

- **Documentation:**
  - [Language overview (`doc/gig-vs-zig.md`)](doc/gig-vs-zig.md) — Gig compared to Zig & compiler pipeline
  - [Pre-proposal -> post-proposal migration guide (`doc/gig-migration.md`)](doc/gig-migration.md) — Adopting Proposals 1 & 2
  - [Porting Zig to Gig (`doc/zig-to-gig.md`)](doc/zig-to-gig.md) & [Stdlib porting guide (`doc/stdlib-porting.md`)](doc/stdlib-porting.md)
  - [Compiler port status (`doc/compiler-port.md`)](doc/compiler-port.md) & [Compiler porting guide (`doc/compiler-porting.md`)](doc/compiler-porting.md)
  - [Gig new keywords (`doc/gig-keywords.md`)](doc/gig-keywords.md), [Retained Zig keywords (`doc/zig-keywords.md`)](doc/zig-keywords.md), & [PEG grammar (`doc/langref/grammar.peg`)](doc/langref/grammar.peg)
  - [Standard library status (`doc/stdlib-port.md`)](doc/stdlib-port.md) & [Roadmap (`doc/PLAN.md`)](doc/PLAN.md)
- **Known limits & open work:**
  - `with(move s, .{ ... })` rebuilds the struct field by field; in-place storage reuse (FBIP) is future work.
  - `.wipe_on_drop` (`F11`) volatile-zeros local `const` and `var` stack slots (and `var` slots before overwrite); unnamed rvalue temporaries/parameters without a pointer-backed slot are not wiped.
  - Self tail calls (`tail return f(...)` inside `f`) lower to loops on every back end; tail calls to *other* functions require the LLVM or C back end.
  - The standard library (`lib/std`, `lib/compiler_rt`) is **69,064 lines** across 167 `.gig` files (`2,854` lines redeemed by the Proposal 1 & Proposal 2 modernization), verified by **700** end-to-end test cases in `test/gig/` and ~1,160 `std` unit test blocks under `-Werror` and leak-checking `std.testing.allocator`.
  - `gig build`, `init`, `fetch`, `libc` and `cache-cat` still need a Gig build runner (`lib/compiler/Maker.gig`), and `doc/langref.html.in` still describes upstream Zig (`doc/langref/grammar.peg`, `doc/gig-keywords.md`, and `doc/zig-keywords.md` reflect Gig).

## Building & Testing

Bootstrap the self-hosted Gig compiler (`zig-out/bin/gig`) across all CPU cores using **only a C99/C11 compiler** (no host Zig or LLVM required):

```sh
cc -std=c99 -O2 -o bootstrap bootstrap.c
./bootstrap -j64
```

Or build, test, and install via CMake (also C-only, parallel across all cores):

```sh
cmake -B build
cmake --build build -j64
ctest --test-dir build --output-on-failure -j64
```

Rebuild the compiler from live `.gig` sources, refresh the 64-shard C11 bootstrap, or run the parallel test suite:

```sh
./zig-out/bin/gig build-exe -O ReleaseFast --zig-lib-dir lib -femit-bin=zig-out/bin/gig2 src/main.gig
./zig-out/bin/gig build-exe -O ReleaseFast --zig-lib-dir lib -femit-bin=zig-out/bin/runner test/gig/runner.gig
./zig-out/bin/runner ./zig-out/bin/gig lib test/gig -j 64
```

Run Gig CLI commands:

```sh
./zig-out/bin/gig version
./zig-out/bin/gig fmt --check path/to/file.gig
./zig-out/bin/gig ast-check -Werror path/to/file.gig
./zig-out/bin/gig build-exe -Werror --zig-lib-dir ./lib path/to/main.gig
```

## Architecture Overview

- `src/frontend/` — Decoupled pure-Gig lexer (`tokenizer.gig`), parser (`Parse.gig`), AST (`Ast.gig`), canonical formatter (`Ast/Render.gig`), RLS annotator (`AstRlAnnotate.gig`), and GIR generator (`AstGen.gig`, `Gir.gig`).
- `src/InternPool.gig`, `src/Type.gig`, `src/Sema.gig`, `src/Sema/` — First-class `unique T` / `frozen T` / `&T` / `*raw T` / `unsafe fn` / `region(...)` / container-option typing, `F1`/`F2`/`F3`/`F6`/`F7`/`F12` lowering, local `var` place resolution, `unsafe` context enforcement, generic specialization (`air_ext.gig`), `comptime` evaluator (`comptime_eval.gig`), and `@typeInfo`/`@Type` reflection (`type_info.gig`).
- `src/Gig/Check.gig` — Post-Sema Annotated AIR verifier (`0` `unsafe` blocks: affine moves, local `var` loan & exclusivity, interprocedural return-borrow summary inference, lexical region & stack escape checking, structured concurrency lifetime & task-handle checking, guaranteed tail-call safety).
- `src/Gig/Lower.gig` — Post-verification AIR lowering (zero-cost `move`/`freeze`, composite & conditional RAII destructors, `std.lang.Region` arenas, structured `spawn`/`join`, and guaranteed $O(1)$-stack self-tail-recursion loop lowering).
- `src/codegen/c.gig`, `src/link/C.gig` — Sharded multi-core ISO C11 code generation and parallel native compilation.
- `lib/std/`, `lib/compiler_rt/` — Pure-Gig zero-`&mut`, zero-global-`var` standard library (including `std.heap.SlabAllocator`) and runtime support (see [doc/stdlib-port.md](doc/stdlib-port.md) and [doc/gig-migration.md](doc/gig-migration.md)).
- `test/gig/` — Pure-Gig parallel multi-core test runner (`runner.gig`) covering runtime behavior, memory safety, compile errors, formatter idempotence, and zero-Zig-compatibility suites.
