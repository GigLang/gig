# Crust

**Crust** is a native, memory-safe systems programming language with **no garbage collector, no virtual machine, no mandatory scheduler, no mutable variables (`var`), and no mutable borrows (`mut`/`&mut`)**.

Crust enforces compile-time memory safety and data-race freedom through:

- **Zero Mutable Variables:** Every binding is immutable (`const` only). `var`, compound assignments (`+=`, `-=`, etc.), and `&mut` do not exist.
- **Pure Affine Uniqueness (`unique T` & `move`):** Uniquely owned values transfer ownership by `move` (use-after-move is a compile error). Functional-but-in-place updates (`with(move s, .{ .field = v })` and consume-and-return APIs) update unique storage in place with zero copies.
- **Deep Immutability (`freeze` / `frozen T`):** `freeze(move raw)` consumes a `unique` value and transitively removes write access across all reachable data; any surviving active borrow makes `freeze` a compile error.
- **Lexical Regions (`region name { ... }` & `region(a, b)`):** Implicit scope lifetimes plus named lexical arenas (`connection.dupe(u8, ...)`). Any reference escaping its backing region or local stack frame is a compile error.
- **Structured Concurrency (`scope`, `spawn`, `join`):** Every spawned task belongs to a lexically enclosing `scope` that cancels and drains children on every exit path and forbids borrowing shorter-lived memory.
- **Guaranteed Tail Recursion (`tail return`):** Stateful loops thread updated values and `unique` handles via `tail return`, lowered to $O(1)$ stack loops across all backends and forbidden across active `scope`/`region`/`defer` cleanups or local stack borrows.
- **Stackful `std.Io` & One-Shot Continuations:** Guard-page-protected `std.Io.fiber.FiberStack`, scheduler-free `contextSwitch`, and affine `unique Continuation` handles claimed atomically by at most one event (`ready`, `timeout`, or `canceled`).
- **Explicit `unsafe` Boundary:** Raw pointers (`*raw T`, `[*]raw T`), inline `asm`, pointer casts, `@ptrFromInt`/`@intFromPtr`, non-POD `@bitCast`, `undefined`, untagged unions, `@export`/`@extern`, and `unsafe fn` calls are strictly gated behind `unsafe { ... }` or `unsafe fn`.

## Building & Testing

Build the Crust compiler (`zig-out/bin/crust`) and run the complete Crust language test suite:

```sh
zig build -Dno-langref
zig build test-crust -Dno-lib -Dno-langref
```

Run Crust CLI commands:

```sh
./zig-out/bin/crust version
./zig-out/bin/crust fmt --check path/to/file.crust
./zig-out/bin/crust ast-check path/to/file.crust
./zig-out/bin/crust build-exe --zig-lib-dir ./lib path/to/main.crust
```

## Architecture Overview

- `src/frontend/` — Decoupled Crust lexer (`tokenizer.zig`), parser (`Parse.zig`), AST (`Ast.zig`), canonical formatter (`Ast/Render.zig`), RLS annotator (`AstRlAnnotate.zig`), and ZIR generator (`AstGen.zig`, `Zir.zig`).
- `src/InternPool.zig`, `src/Type.zig`, `src/Sema.zig` — First-class `unique T` / `frozen T` / `&T` / `*raw T` / `unsafe fn` / `region(...)` typing, `Block.unsafe_ctx` enforcement, and `comptime` reflection (`std.lang.Type`).
- `src/Crust/Check.zig` — Post-Sema Annotated AIR verifier (affine moves, transitive shared-borrow exclusivity, lexical region & stack escape checking, structured concurrency lifetime & task-handle checking, guaranteed tail-call safety).
- `src/Crust/Lower.zig` — Post-verification AIR lowering (zero-cost `move`/`freeze`, `std.lang.Region.init`/`deinit`, structured `spawn`/`join`, and guaranteed $O(1)$ stack self-tail-recursion loop lowering).
- `lib/std/` — Pure-Crust zero-`var`, zero-`mut` standard library (`lang.crust`, `Io.crust`, `Io/fiber.crust`, `mem.crust`, `heap.crust`, `ArrayList.crust`, `HashMap.crust`, `sync.crust`, `debug.crust`, `start.crust`, `testing.crust`).
- `test/crust/` — End-to-end runtime, compile-error, formatter, and zero-Zig-compatibility test suite.
