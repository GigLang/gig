# Gig compared to Zig

Gig is a separate language, not a Zig dialect. It was forked from the Zig 0.17.1 compiler, keeps most of Zig's
surface (`comptime`, error unions, optionals, explicit allocators, `defer`/`errdefer`, reflection) and replaces
Zig's permissive memory model with one the compiler proves safe. Gig source files end in `.gig`; `.zig` files
are rejected. There is no compatibility mode.

This note is a short orientation. [README.md](../README.md) says what is implemented and what is not,
[gig-migration.md](gig-migration.md) covers migrating pre-proposal Gig to post-proposal Gig, and
[PLAN.md](../PLAN.md) has the roadmap with a status table.

## 1. Overview

| | Zig | Gig |
|---|---|---|
| Bindings | `const`, `var` (local & global) | `const` everywhere + **function-local** `var` / `comptime var` (`=`, `+=`, `while : (step)`); **no** global/container `var` or `threadlocal` |
| Mutation | through `*T` or `var` | local `var` places (`v = ...`, `v.f += 1`, `arr[i] = x` when unborrowed) + consuming `unique T` (`with(move s, .{ .f = v })`); **no** `&mut` / safe `*T` |
| Borrows | `*T`, `*const T`, `[]T`, `[]const T` | `&T` and `[]T`, both read-only; there is no `&mut` |
| Raw pointers | `*T`, `[*]T`, `[*c]T` | `*raw T`, `[*]raw T`, and only inside `unsafe` (`@ptrCast(&var_place)` needs no `@constCast`); bare `*T` and C pointers are errors |
| Ownership | manual, by convention | `unique T` is affine: using it after `move` (or borrowing an unbound owned temporary) is a compile error |
| Immutability | `const` is shallow | `freeze(move x)` gives `frozen T` (deeply read-only, `Sync`, and auto-borrows to `&T` on method calls) |
| Cleanup & secrets | `defer` and manual `deinit` | `deinit(self: unique T)` runs automatically; `.must_consume` enforces linear consumption; `.wipe_on_drop` volatile-zeros `const`/`var` slots |
| Type metadata | ad-hoc decls | validated header options `struct(.must_consume, .unsafe_init, .unsafe_sync, ...)` + file-root `struct(...);` |
| Tuple types | `struct { A, B }` | `(A, B)` (`()` empty, `(A,)` 1-tuple) and `struct { A, B }` |
| Memory lifetime | up to the programmer | `region name { }` arenas + `region(...)` return clauses (with single-source fn-ptr coercion); escaping borrows are errors |
| Concurrency | `std.Io` plus whatever you build | `scope { spawn f(x); join .{ a, b } }`: no task outlives its scope or borrows a `var` |
| Loops & arrays | `var` and `while` / `for` | local `var` + `while : (step)`, fold `for (acc = 0; xs) \|x\| ...`, array-producing `for (xs) \|x\| ...`, spread `..x` / `..@splat(v)` / `**`, and O(1)-stack `tail return` |
| Unsafe operations | allowed everywhere | gated behind `unsafe { }`, `unsafe(expr)`, or `unsafe fn` |
| Runtime safety checks | on by default in `debug` and `safe` | on by default in all four modes |

The sections below take the main differences one at a time.

### Ownership, local `var`, and mutation

Gig separates **local variable mutation** from **aliased pointer mutation**:
- Inside `fn` and `test` blocks, `var` (and `comptime var`) declares a mutable local binding with a mandatory initializer (`var count: usize = 0;`), supporting `=`, all 17 compound assignment operators (`+=`, `^=`, `<<=`, ...), mixed destructuring (`it, const item = it.next();`), field/element place writes (`point.x += 1; buf[i] = b;`), and `while (cond) : (step)`. Unused `var` mutability (`V3`), container/global `var`, and `threadlocal` (`V4`) are compile errors.
- Safe pointers (`&T`, `[]T`) are **always** read-only—there is no `&mut` or safe `*T`. Assigning to a `var` place while any overlapping borrow (`&v`, `v[a..b]`) or second name of an owned value is live is rejected by `Check.zig` (`X3a`–`X3c`).
- Owned containers and handles (`unique T`) change state by consuming the old value and returning the new one (`with(move s, .{ .f = s.f + 1 })`, where update expressions evaluate *before* `move s` via `F7`). Callers can rebind a local `var` (`list = try list.append(1);`), which drops any live owned value on overwrite (`O3`). (In-place storage reuse for `with` is not yet implemented: `with` rebuilds the struct field by field.)

```gig
fn push(list: unique List, x: u32) unique List { ... }

var l = List.init(gpa);
l = push(move l, 1);   // `l` is moved into `push` and reinitialized with the updated `List`
```

Moves can be partial (a field of a `unique` struct) and per path: a value moved on one branch only is
tracked as "maybe moved" and its destructor is guarded by a runtime drop flag; a field that is destroyed on
its own has its own flag. Every transfer of such a value is written with `move`, including a copy into a
result (`if (c) .{ ... } else move b`). A second name in a block that runs on some paths only, or in a loop,
is such a transfer too (`const b = move a;`, `if (move opt) |v|`, `switch (move u)`): without `move` the
value would be destroyed under the second name, and a destructor sets no flag.

An owned value of a type with `.interior_mutable` state is one object wherever it is bound: what its `&self`
methods write is what its destructor and its next owner see, also when it is bound to a `const` or passed as
a parameter.

### Borrows, `freeze` and regions

`&T` and `[]T` are shared and read-only. While one is alive the value cannot be moved, reassigned, consumed,
frozen or destroyed. `freeze(move raw)` consumes a `unique` value and makes everything reachable from it
read-only; it is rejected if any borrow is still alive. A `frozen T` can be shared freely, including between
tasks, and auto-borrows to `&T` on method calls (`cfg.read()`, `F10`).

`region name { ... }` is a lexical arena (`name.dupe(u8, ...)`). A reference that escapes the region, or a
function's stack frame, is a compile error. Functions can say which input regions a result borrows from
(`return_regions` in `std.lang.Type.Fn.Attributes`). The annotation is part of the function's type: a
function coerces to a function pointer type that carries an annotation if it promises no more than that
type does, or—when unannotated—if it has a single origin-bearing parameter covered by the target annotation
(`F12`). The result type has to hold a borrow for the annotation to mean something: a view type that holds
only a raw pointer carries its lifetime in a zero-length borrow field (`_borrowed: [0]&T = .{}`), and an
annotation on a function that returns such a type without one is an error.

### Destructors, linear types, `.wipe_on_drop`, and container header options

`pub fn deinit(self: unique T) void` is called when a binding that owns a `T` goes out of scope (or is
overwritten in a `var`), on every exit path (normal, `try`, early `return`/`break`). Borrowing an unnamed
owned temporary without binding or moving it is rejected. A `tail return` must transfer the owner or finish
its cleanup before the call. The compiler recursively drops owned fields of aggregates without a destructor
and handles by-value `if`, `while` and `switch` payloads.

Container properties are declared in the type header (`F14`, exposed on `@typeInfo(T).*.options`):
- `struct(.must_consume) { ... }` (also valid on `packed struct(Int, .must_consume)`, `enum(..., .must_consume)`, `union(..., .must_consume)`, and file-root `struct(.must_consume);`) turns a type into a linear one: dropping it silently is an error.
- `struct(.wipe_on_drop) { ... }` / `union(..., .wipe_on_drop) { ... }` (`F11`, non-`packed`, without `deinit`) volatile-zeros local `const` and `var` stack slots on drop and before `var` overwrite.
- `.interior_mutable`, `.unsafe_init`, `.unsafe_send`, `.unsafe_send_if_send = T`, `.unsafe_sync`, `.unsafe_sync_if_sync = T`, `.unsafe_sync_if_send = T` govern encapsulation and concurrency contracts. Legacy body declarations (`pub const must_consume = true;`, `pub unsafe fn unsafeSend() void {}`, etc.) emit compiler warnings and fail `-Werror`.

### Structured concurrency

```gig
const a_val, const b_val = scope blk: {
    break :blk join .{ spawn load(x), spawn load(y) };
};
```

`spawn` returns an affine `Task(R)`; `join` consumes a single `Task(R)`, a tuple of handles, or an `[N]Task(R)`
array (`N <= 256`, spawning all tasks before awaiting index `0`, `F6`) and yields the result(s). `join` itself
never cancels the scope. A task handle cannot leave its `scope`, and a task cannot borrow a mutable local `var`
(`C1`) or memory that dies before the scope does. Reaching the end of the `scope`'s block, or `break :blk v`
targeting the `scope`'s own label (`scope blk: { ... }`), drains remaining tasks without canceling. Any exit
past the `scope` (an unhandled `try` error, `return`, or `break` to a label *outside* the `scope`) cancels
unfinished tasks first and still waits for every task to finish before leaving the scope. For bounded-width
parallel reductions, `std.Io.reduceWaves` builds on `scope` + array `for` + `join`.

By default tasks are cooperative fibers (`std.lang.yieldNow()` and `checkCancel()` are the suspension and
cancellation points). `scope(io)` with `std.Io.Threaded` runs each task on its own OS thread.

What a task receives is checked for thread safety whichever backend runs it. A value that is shared (`&T`,
`[]T`, `frozen T`, a container-level `const`) must be `Sync`: no raw pointer and no `.interior_mutable` type,
unless the type promises `.unsafe_sync`. An interior-mutable type without that promise can still be used inside
one task, and a copy of it can be handed to another.

### `for` capture ownership vs `catch` captures

By-value captures of owned (`unique` / `must_consume`) elements in `for` (statement `for`, array-producing
`for`, and fold `for`) require passing an array value with explicit `move` (`for (move arr) |x| ...`), which
destructures `arr` once into independent per-element owners and drops any un-moved element at iteration exit or
early unwind. Capturing owned elements by value from a slice or reference (`for (slice) |x|` or `for (&arr) |x|`)
is a compile error; borrow elements via `|*x|` (or index `&arr[i]` in array-producing `for`). By contrast,
`expr catch |err| ...` captures only the plain `error` tag after an owned payload was never produced, so `err`
is always a copyable value with no ownership transfer.

### Loops, folds, array comprehensions, and tail calls

Gig supports both imperative local loops and expression-oriented iteration:
- **Local `var` + `while (cond) : (step)` / `for`:** Familiar in-function state updates, shrinking-slice scans, and carry loops (`var acc: u64 = 0; for (xs) |x| acc += x;`).
- **Stateful fold `for` (`F3`):** `for (acc: u64 = 0; xs) |x| acc + x` folds plain or `unique` state (no borrows or task handles in state) over slices, arrays, and ranges (`0..n`), unrolling up to `64` iterations (`256` for moved owned arrays, unlimited at `comptime`) and lowering to a runtime slot loop otherwise.
- **Array-producing `for` (`F1`) & spread (`F2`):** `for (0..N) |i| f(i)` and `for (a, b) |x, y| x + y` build `[N]E` arrays at `comptime` or runtime (using a runtime loop above `64` for plain `E`, or unrolling up to `256` for owned/borrow `E`); array literals also accept `..arr`, `..move arr`, and `..@splat(v)` alongside `**`.
- **Verified tail calls (`tail return f(args)`):** Must reuse the current frame or fail to compile. Rejected across an active `scope`, `region` or `defer`, and when an argument borrows from the current stack frame. Self tail calls become a loop before code generation and so work on every back end; tail calls to other functions need the LLVM or C back end.

### The `unsafe` boundary

Raw pointers, inline `asm`, pointer casts, `@ptrFromInt`/`@intFromPtr`, non-POD `@bitCast`, `@memcpy`/`@memmove`/`@memset`, `@cVaArg`/`@cVaCopy`/`@cVaEnd`, `undefined`, untagged unions, `@export`/`@extern` and calls to `unsafe fn` are only allowed inside `unsafe { }`, `unsafe(expr)` (`F8`), or an `unsafe fn`. Inside `unsafe`, `@ptrCast(&place)` on a mutable `var` place yields `*raw U` / `[*]raw U` / `[]raw U` / `?*raw U` directly without `@constCast` (`U1`), while bare `@constCast(&x)` on a safe reference remains an error (`W2`). The `unsafe` check applies wherever code is evaluated, also in the operand of `@TypeOf` and in a function that is called at compile time. The runtime itself (fibers, threads, the region arena) is written in Gig with `unsafe` blocks.

`@errorReturnTrace()` returns a raw pointer (`?*raw std.lang.StackTrace`): the trace lives in a stack frame
that the compiler knows no lifetime for, so reading or writing it is a raw-pointer access.

`std.lang.Optimize.runtimeSafety()` reports the default for an optimization mode. It returns `true`
for `.debug`, `.safe`, `.fast` and `.small`. A local `@setRuntimeSafety(false)` requires an `unsafe`
context and leaves the reported default unchanged.

### Smaller syntax changes

`[]const T`, `[*c]T`, bare `*T`, container-level `var`, `threadlocal`, and the old `async`/`suspend`/`resume`/`nosuspend`/`anyframe` syntax are removed, each with its own diagnostic. Tuple types can be written `(A, B)` (`()` empty, `(A,)` 1-element; `(A)` is grouping, `F9`). Gig has 53 reserved keywords (41 inherited from Zig including local `var`, plus 12 new keywords: `unique`, `frozen`, `move`, `freeze`, `with`, `region`, `scope`, `spawn`, `join`, `tail`, `unsafe`, `raw`; escape identifier collisions with `@"join"`). Pass `-Werror` (`-fwarnings-as-errors`) to reject compiler warnings such as deprecated body markers.

## 2. Implementation details

The stage-0 compiler is the Zig compiler with a new frontend and two Gig-specific passes. It is still written
in Zig and built with a host Zig 0.17.1; porting it to Gig has not started.

### Pipeline

```
source (.gig)
  -> src/frontend/   Tokenizer, Parse, Ast, Render (formatter), AstRlAnnotate, AstGen -> GIR
  -> src/Sema.zig    GIR -> AIR, with unique/frozen/&/raw types and the unsafe check
  -> src/Gig/Check.zig   safety checker over AIR (moves, borrows, regions, tasks, tail calls)
  -> src/Gig/Lower.zig   removes the Gig markers, expands drops, lowers regions and tail calls
  -> code generation   self-hosted x86_64 (runnable here), C, LLVM (not linked here), others
```

### Frontend and GIR

The parser accepts the Gig grammar and refuses removed Zig syntax. `AstGen` makes the ownership rules
explicit in GIR: a `unique` binding gets a synthetic *drop scope* (a defer that emits a `gig_drop`
instruction), a bare identifier used as a `return`, `break` or call argument becomes an implicit `move`, and
`tail return` gets its drops generated between the last argument and the call (`gig_tail_drops`). New GIR
extended instructions carry `gig_drop`, `gig_scope_cancel` and the scope/spawn/join/region/move/freeze
operations. The GIR cache key includes the size of the instruction enums so an old cache is never reused.

### Types and Sema

`unique`, `frozen`, `&T` and `*raw T` are part of the type (pointer flags plus qualifier types), interned in
`InternPool` like any other type. Sema enforces `unsafe` through `Block.unsafe_ctx`, resolves `with`,
`must_consume` and `deinit`, and emits marker instructions into AIR: `gig_move`, `gig_freeze`,
`gig_region_begin/end`, `gig_scope_begin/end`, `gig_spawn` and `gig_drop`. A `scope`, `spawn` or `join` is
turned into ordinary calls of `std.lang.Scope.init/initIo/cancel/drain/spawnTask` and the handle's `join`; the
markers exist only so the checker can see them. An owned value that is known at compile time becomes a
`gig_move` instruction when it enters run-time code, so the checker sees one owner for it. For the same reason
an owned value cannot be a `comptime` field or a `comptime` argument, an owned struct, union or enum must
have a size at run time and cannot hold compile-time-only data (a `type` field), and an owned value cannot be
read out of compile-time memory through a pointer or a slice, also not by a capture of a `switch`. Reflection (`std.lang.Type`) exposes the Gig attributes.

### The checker (`src/Gig/Check.zig`)

A pass over AIR after Sema. It tracks *places* (an allocation or SSA value and its fields) through a lattice
`initialized | moved | maybe_moved | empty`, joining at control-flow merges and refining on null and error checks
(`if (x) |v|`). From that it reports use after move, partial-move conflicts, conflicting
shared borrows, `freeze` with a live borrow, references escaping a region or frame, task handles escaping
their scope, borrowed memory outliving a task, unsafe tail calls, and leaked `must_consume` values. A store of
an owned value is a move, unless Sema marked the destination as a slot that it made only to take an address.
For a destructor type that is moved on only some paths it allocates a drop flag instead of failing, one for
each place that is destroyed on its own (so a field can have its own flag), and it requires every consumer of
a flagged value to be an explicit `move`. A destructor sets no flag: a value that was destroyed under a second
name on some paths only, or in a loop, is an error at the next point where it would be destroyed. The same
holds for a value that is destroyed as a whole (a struct with `deinit`, an optional, a union) after a part of
it was moved out or destroyed on some path; the checker keeps that fact per path, because the place states
cannot tell it after a join.

### Lowering (`src/Gig/Lower.zig`)

Rewrites function bodies in place, keeping instruction counts fixed except where a marker is wrapped into a
block. It turns `gig_drop` into a `deinit` call, or for a flagged value into
`{ moved = load flag; flag = false; if (!moved) deinit }`; turns `gig_move` of a flagged value into a flag
store, or into a block of stores when the move covers several flagged places (`move p` sets the flags of
`p.first` and `p.second`); turns an `initInline` region into a block that reserves 2 KiB in the caller's
frame; and turns a self tail call into a branch back to the function entry, so the stack is O(1) on every
back end.

### Runtime (written in Gig, in `lib/std/`)

- **Regions** (`std.lang.Region`): a chunked arena. The first chunk lives in the creator's stack frame, later
  chunks are mapped on demand and unmapped at the end. A small region never calls `mmap`.
- **Tasks** (`std.lang.Scope`, `Task`): the scope keeps a list of task blocks. Fiber tasks start lazily on
  1 MiB guard-paged stacks (`std.Io.fiber.contextSwitch`) and a `join` runs the awaited task, giving the
  others a turn whenever it yields. Thread tasks use a raw `clone`, with stacks carved from one reserved
  address range, and wait on futexes; "which task runs on this thread" is read from the stack pointer.
  Gig has no mutable globals, so the "current task" table lives in one page mapped at a fixed address.
- **`std.Io`**: a vtable interface with `Threaded` and `FiberBackend`; continuations are one-shot affine
  handles claimed atomically by at most one event.

### Back ends

The Zig back ends are reused. In this build only the self-hosted x86_64 back end can produce executables (no
LLVM is linked), so the test suite runs on it. Cases marked `// ALSO: c-backend` also run via C when `cc` is available.
On the native back ends a tail call to another function is rejected with a diagnostic; this is future work.

### Tests

`zig build test-gig -Dno-lib` runs `test/gig/runner.zig` over `.gig` files in `behavior`, `compile_errors`,
`concurrency`, `regions`, `tailcalls`, `stdlib`, `memory_safety`, `fmt` and `zero_zig_compat`. A native behavior
test fails if the AIR verifier reports errors. `// ALSO: release` repeats its runtime checks in ReleaseSafe,
ReleaseFast and ReleaseSmall. See the [memory-safety review](audit/astra6.3ultra-memory_safety-2026.12.17-zig-be248cc1-gig-704f13e0.md) for how to
interpret the different test outcomes.

## 3. What is not there yet

Open work includes in-place reuse for `with`, native-backend tail calls to other functions, running the LLVM
back end and its Gig-specific attributes, and thread tasks beyond Linux x86_64 (aarch64 compiles but has
not been run). See the [standard library port](stdlib-port.md) and [roadmap](../PLAN.md) for remaining
library, tooling, language reference and self-hosting work.
