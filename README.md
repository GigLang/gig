# Gig: a memory-safe runtime-less system language with coroutines

Think of Gig as taking the best from Zig, Rust, Go: it is Zig with Rust-style memory safety, but no lifetime annotations, and stackful coroutines (fibers) instead of `async`/`await` (like in Go, but with no runtime/garbage collector).

## TL;DR

Think of Gig as Zig with Rust-style memory safety, minus Rust's complexity. You keep Zig's simple, explicit style, compile-time code (`comptime`), and no garbage collector or runtime. Like Rust, the compiler catches use-after-move, dangling references, forgotten cleanup and data races, and runs destructors for you. The differences from Rust are these:

- **No mutable references:** there is no `mut`, `&mut` or `var`; everything is `const`. To change something you pass an owned value to a function and get the updated value back.
- **No lifetime annotations:** references are tied to scopes called regions, and the compiler infers most of it.
- **Stackful coroutines instead of `async`/`await`:** concurrent tasks are fibers, each with its own stack, so any ordinary function can suspend. There are no `async` functions and no function colouring, and Zig's old `async`/`suspend`/`resume` syntax is removed. You write `scope { spawn ...; join ... }` and no task can outlive its scope. Pass a threaded `std.Io` as `scope(io)` and the same code runs on OS threads.
- **Loops without `var`:** a `tail return` statement is guaranteed not to grow the stack.

It's early. The compiler is still written in Zig.

## Overview

**Gig** is a native, memory-safe systems programming language with **no garbage collector, no virtual machine, no mandatory scheduler, no mutable variables (`var`), and no mutable borrows (`mut`/`&mut`)**.

Gig's memory-safety and data-race guarantees apply to safe code. The compiler checks ownership and borrowing statically. Some checks, including dynamic bounds and allocator identity, happen at runtime. All four optimization modes enable runtime safety checks by default. Safe callers also depend on the compiler, back ends and the implementations of `unsafe` operations, including those inside the standard library.

- **Zero Mutable Variables:** Every binding is immutable (`const` only). `var`, compound assignments (`+=`, `-=`, etc.), and `&mut` do not exist.
- **Pure Affine Uniqueness (`unique T` & `move`):** Uniquely owned values transfer ownership by `move` (use-after-move is a compile error). Functional updates (`with(move s, .{ .field = v })` and consume-and-return APIs) consume the old value and produce the new one; reusing the old storage in place is future work.
- **Deep Immutability (`freeze` / `frozen T`):** `freeze(move raw)` consumes a `unique` value and transitively removes write access across all reachable data; any surviving active borrow makes `freeze` a compile error.
- **Lexical Regions (`region name { ... }` & `region(a, b)`):** Implicit scope lifetimes plus named lexical arenas (`connection.dupe(u8, ...)`). Any reference escaping its backing region or local stack frame is a compile error.
- **Structured Concurrency (`scope`, `spawn`, `join`):** Every spawned task belongs to a lexically enclosing `scope`: no task outlives its scope, and task handles cannot escape it. By default tasks are cooperative fibers: `spawn` queues one, `join` or the end of the scope starts it on its own stack, and it runs until it finishes or calls `std.lang.yieldNow()`. With `scope(io)` on a `std.Io.Threaded` backend every task runs on its own OS thread (Linux x86_64). Normal fallthrough at the end of `scope` drains unjoined tasks to completion; leaving a scope early (`try` error, `return`, `break`, or `continue`) or canceling its `io`/enclosing scope cancels unfinished children first (skipping unstarted skippable tasks and signaling `error.Canceled` at `std.lang.checkCancel()`) before draining. Borrowing shorter-lived memory or sharing unsynchronized raw-pointer state is rejected.
- **Guaranteed Tail Recursion (`tail return`):** Stateful loops thread updated values and `unique` handles via `tail return`. Self tail calls are lowered to $O(1)$ stack loops on every back end; tail calls to other functions need the LLVM or C back end (the native back ends are future work). Tail calls are forbidden across active `scope`/`region`/`defer` cleanups or local stack borrows.
- **Stackful `std.Io` & One-Shot Continuations:** Guard-page-protected `std.Io.fiber.FiberStack`, scheduler-free `contextSwitch`, and affine `unique Continuation` handles claimed atomically by at most one event (`ready`, `timeout`, or `canceled`).
- **Explicit `unsafe` Boundary:** Raw pointers (`*raw T`, `[*]raw T`), inline `asm`, pointer casts, `@ptrFromInt`/`@intFromPtr`, non-POD `@bitCast`, `undefined`, untagged unions, `@export`/`@extern`, and `unsafe fn` calls are strictly gated behind `unsafe { ... }` or `unsafe fn`.

## Status

Gig is early. The stage-0 compiler is written in Zig and is built by a host Zig 0.17.1 toolchain; `build.zig`, `build.zig.zon`, `src/` and the test harness `test/gig/runner.zig` are the only Zig files in the repository, and they stay until self-hosting (PLAN.md, Phase 9).

A first implementation pass of PLAN.md Phases 0-8 is in place. Run the end-to-end cases in `test/gig/` with `zig build test-gig -Dno-lib`. See the [roadmap](PLAN.md), [language overview](doc/gig-vs-zig.md) and [memory-safety conformance review](doc/audit/astra6.3ultra-memory_safety-2026.12.17-zig-be248cc1-gig-704f13e0.md) for the guarantees tested and the limits of that evidence.

- `with(move s, .{ ... })` rebuilds the struct field by field. Guaranteed in-place storage reuse, stack elimination of implicit regions and the zero-copy IR tests of Phase 6 are future work. Named regions are a chunked arena (`std.lang.Region`) whose first chunk lives in the caller's stack frame.
- Values are dropped when their binding's scope ends (`pub fn deinit(self: unique T) void`) and `pub const must_consume = true;` types must be consumed. Conditional moves use runtime drop flags. The compiler also schedules cleanup for owned `if`, `while` and `switch` payloads and recursively drops owned fields of aggregates without their own destructor.
- Suspension points in tasks are explicit (`std.lang.yieldNow()`, `std.lang.checkCancel()`, `io.yield()`); blocking OS syscalls do not suspend a fiber by themselves. Parallel tasks are implemented for Linux x86_64 (the aarch64 code compiles, untested on hardware), one OS thread per task (256 pooled guarded stacks plus dynamic overflow guarded stacks).
- **Future work: native-backend tail calls to other functions.** Self tail calls (`tail return f(...)` inside `f`) are turned into a loop before code generation, so they do not depend on the back end. A tail call to a *different* function is only supported by the LLVM and C back ends; on the native back ends it is rejected with a compile error, nothing else is disabled. The LLVM back end is not linked into the compiler built here, so its Gig-specific attributes (`noalias`/`readonly`/`dereferenceable`) were checked to compile but not run, and `!invariant.load`/`!alias.scope` metadata is not emitted.
- The standard library is about 62,000 lines of Gig covering `mem`, `math`, `fmt`, `Io.Writer`/`Reader`, `unicode`, `hash`, `Random`, `crypto` (hashes, MACs, ChaCha20-Poly1305, AES), containers and allocators, `sort`, `os`/`posix`/`fs`/`time`/`process` on Linux, and `compiler_rt` for x86_64. Not ported: `compress`, `json`/`zon`, `tar`/`zip`, `http`/`net`, the debug-info readers, `Build`, and other operating systems; aarch64 code is compile-checked only. [doc/stdlib-port.md](doc/stdlib-port.md) lists every original module, what is missing and why.
- `gig build`, `init`, `fetch`, `libc` and `cache-cat` need a build runner written in Gig (`lib/compiler/Maker.gig`), and `gig rc`, `objcopy`, `objdump`, `std`, `reduce` and `translate-c` need Gig ports of the former Zig tools. None of these exist yet.
- The language reference (`doc/langref.html.in`) still describes Zig.

## Building & Testing

Build the Gig compiler (`zig-out/bin/gig`) and run the complete Gig language test suite:

```sh
zig build -Dno-lib
zig build test-gig -Dno-lib
```

Run Gig CLI commands:

```sh
./zig-out/bin/gig version
./zig-out/bin/gig fmt --check path/to/file.gig
./zig-out/bin/gig ast-check path/to/file.gig
./zig-out/bin/gig build-exe --zig-lib-dir ./lib path/to/main.gig
```

## Architecture Overview

- `src/frontend/` — Decoupled Gig lexer (`tokenizer.zig`), parser (`Parse.zig`), AST (`Ast.zig`), canonical formatter (`Ast/Render.zig`), RLS annotator (`AstRlAnnotate.zig`), and GIR generator (`AstGen.zig`, `Gir.zig`).
- `src/InternPool.zig`, `src/Type.zig`, `src/Sema.zig` — First-class `unique T` / `frozen T` / `&T` / `*raw T` / `unsafe fn` / `region(...)` typing, `Block.unsafe_ctx` enforcement, and `comptime` reflection (`std.lang.Type`).
- `src/Gig/Check.zig` — Post-Sema Annotated AIR verifier (affine moves, transitive shared-borrow exclusivity, lexical region & stack escape checking, structured concurrency lifetime & task-handle checking, guaranteed tail-call safety).
- `src/Gig/Lower.zig` — Post-verification AIR lowering (zero-cost `move`/`freeze`, `std.lang.Region.init`/`deinit`, structured `spawn`/`join`, and guaranteed $O(1)$ stack self-tail-recursion loop lowering).
- `lib/std/`, `lib/compiler_rt/` — Pure-Gig zero-`var`, zero-`mut` standard library and runtime support (see [doc/stdlib-port.md](doc/stdlib-port.md) for the module list, [doc/stdlib-porting.md](doc/stdlib-porting.md) for how Zig code is translated).
- `test/gig/` — End-to-end runtime, compile-error, formatter, and zero-Zig-compatibility test suite.
