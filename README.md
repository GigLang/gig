# Gig

**Gig** is a native, memory-safe systems programming language with **no garbage collector, no virtual machine, no mandatory scheduler, no mutable variables (`var`), and no mutable borrows (`mut`/`&mut`)**.

Gig enforces compile-time memory safety and data-race freedom through:

- **Zero Mutable Variables:** Every binding is immutable (`const` only). `var`, compound assignments (`+=`, `-=`, etc.), and `&mut` do not exist.
- **Pure Affine Uniqueness (`unique T` & `move`):** Uniquely owned values transfer ownership by `move` (use-after-move is a compile error). Functional updates (`with(move s, .{ .field = v })` and consume-and-return APIs) consume the old value and produce the new one; reusing the old storage in place is a planned optimization that is not implemented yet.
- **Deep Immutability (`freeze` / `frozen T`):** `freeze(move raw)` consumes a `unique` value and transitively removes write access across all reachable data; any surviving active borrow makes `freeze` a compile error.
- **Lexical Regions (`region name { ... }` & `region(a, b)`):** Implicit scope lifetimes plus named lexical arenas (`connection.dupe(u8, ...)`). Any reference escaping its backing region or local stack frame is a compile error.
- **Structured Concurrency (`scope`, `spawn`, `join`):** Every spawned task belongs to a lexically enclosing `scope`: tasks are queued by `spawn`, started by `join` or when the scope ends, and no task outlives its scope. Leaving through an error cancels the tasks that have not started. Borrowing shorter-lived memory is rejected. Scheduling is cooperative and single-threaded for now.
- **Guaranteed Tail Recursion (`tail return`):** Stateful loops thread updated values and `unique` handles via `tail return`, lowered to $O(1)$ stack loops across all backends and forbidden across active `scope`/`region`/`defer` cleanups or local stack borrows.
- **Stackful `std.Io` & One-Shot Continuations:** Guard-page-protected `std.Io.fiber.FiberStack`, scheduler-free `contextSwitch`, and affine `unique Continuation` handles claimed atomically by at most one event (`ready`, `timeout`, or `canceled`).
- **Explicit `unsafe` Boundary:** Raw pointers (`*raw T`, `[*]raw T`), inline `asm`, pointer casts, `@ptrFromInt`/`@intFromPtr`, non-POD `@bitCast`, `undefined`, untagged unions, `@export`/`@extern`, and `unsafe fn` calls are strictly gated behind `unsafe { ... }` or `unsafe fn`.

## Status

Gig is early. The stage-0 compiler is written in Zig and is built by a host Zig 0.17.1 toolchain; `build.zig`, `build.zig.zon`, `src/` and the test harness `test/gig/runner.zig` are the only Zig files in the repository, and they stay until self-hosting (PLAN.md, Phase 9).

A first implementation pass of PLAN.md Phases 0-8 is in place and covered by the 82 end-to-end cases in `test/gig/` (`zig build test-gig -Dno-lib`). See the status table at the top of [PLAN.md](PLAN.md). Known gaps:

- `with(move s, .{ ... })` currently rebuilds the struct field by field. Guaranteed in-place storage reuse, stack elimination of implicit regions and the zero-copy IR tests of Phase 6 are not implemented yet.
- Values are dropped when their binding's scope ends (`pub fn deinit(self: unique T) void`) and `pub const must_consume = true;` types must be consumed, but there are no runtime drop flags: a value with a destructor that is moved on only some paths is rejected. Bindings introduced by `if`/`while`/`for`/`switch`/`catch` captures are not dropped.
- `spawn` queues a task and `join` or the end of the `scope` runs it. There is no parallelism, tasks cannot suspend, and cancellation only skips tasks that have not started.
- Non-self tail calls are only supported by the LLVM and C back ends; the LLVM back end is not linked into the compiler built here, so its Gig-specific attributes were checked to compile but not run.
- The standard library is a small core: `lang`, `debug`, `start`, `testing`, `Target`, `SemanticVersion`, `Io` with fibers, `mem`, `heap`, `ArrayList`, `HashMap` and `sync`. There is no `fmt`, `fs`, `posix`, `crypto`, ... yet.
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

- `src/frontend/` — Decoupled Gig lexer (`tokenizer.zig`), parser (`Parse.zig`), AST (`Ast.zig`), canonical formatter (`Ast/Render.zig`), RLS annotator (`AstRlAnnotate.zig`), and ZIR generator (`AstGen.zig`, `Zir.zig`).
- `src/InternPool.zig`, `src/Type.zig`, `src/Sema.zig` — First-class `unique T` / `frozen T` / `&T` / `*raw T` / `unsafe fn` / `region(...)` typing, `Block.unsafe_ctx` enforcement, and `comptime` reflection (`std.lang.Type`).
- `src/Gig/Check.zig` — Post-Sema Annotated AIR verifier (affine moves, transitive shared-borrow exclusivity, lexical region & stack escape checking, structured concurrency lifetime & task-handle checking, guaranteed tail-call safety).
- `src/Gig/Lower.zig` — Post-verification AIR lowering (zero-cost `move`/`freeze`, `std.lang.Region.init`/`deinit`, structured `spawn`/`join`, and guaranteed $O(1)$ stack self-tail-recursion loop lowering).
- `lib/std/` — Pure-Gig zero-`var`, zero-`mut` standard library (`lang.gig`, `Io.gig`, `Io/fiber.gig`, `mem.gig`, `heap.gig`, `ArrayList.gig`, `HashMap.gig`, `sync.gig`, `debug.gig`, `start.gig`, `testing.gig`).
- `test/gig/` — End-to-end runtime, compile-error, formatter, and zero-Zig-compatibility test suite.
