# Gig Implementation Plan

> **Base snapshot:** Zig `0.17.1` release commit (`be248cc1fdc3cc654f9ec8ba68514bcb93b204fe`), initialized as a standalone root commit with no upstream remote or inherited git history.
> **Design policy:** Gig is a **new language**. There is **no backward compatibility** with traditional unsafe Zig, no legacy `.zig` compatibility mode, and no ability to compile unguarded unsafe Zig code.

---

## Implementation Status

Status of the roadmap in section 4, as verified by `zig build test-gig -Dno-lib`. Behavior and concurrency tests marked `// ALSO: c-backend` (including `stdlib_collections_and_sync`, `canonical_handler`, and `scope_owned_args_always_finish`) also build and run through `-ofmt=c`. "Done" means the listed exit criteria are met by the tests; the right-hand column lists what is still open.

| Phase | Status | Evidence | Still open |
|---|---|---|---|
| 0. Rebrand, prune, decouple | Done | `zig build`, `bootstrap.c`, and `CMakeLists.txt` yield `gig`; `.zig` inputs are rejected; `test-gig` harness; frontend lives in `src/frontend/` | Legacy `ci/*-debug.sh` scripts still come from upstream Zig |
| 1. Lexer, grammar, AST, formatter, RLS, GIR | Done | `fmt/canonical_examples`, 8 `zero_zig_compat` cases | `dump-gir` on the canonical examples is not covered by a test |
| 2. `unsafe` boundary | Done | `unsafe_*` compile-error cases, `unsafe_boundary_ok`, `maybe_uninit`, `maybe_uninit_assume_init_needs_unsafe`, `comptime_call_unsafe_fn`, `comptime_unsafe_boundary`, `disable_runtime_safety`, `optimize_runtime_safety` | The comptime pair covers calls to `unsafe fn`. See the [conformance review](doc/audit/astra6.3ultra-memory_safety-2026.12.17-zig-be248cc1-gig-704f13e0.md) for the results across optimization modes and the limits of the verification. |
| 3. `unique` / `frozen` types | Done | `frozen_*`, `freeze_non_unique`, `reflect_gig_attributes` (`return_regions`, pointer `capability()`) | No dedicated `Type.task` / `continuation` / `region_handle` variants (they are ordinary library structs); `Pointer.Size.c` is still in `std.lang` |
| 4. Safety checker (moves, borrows, freeze, regions) | Done | `use_after_move*`, `partial_move_*`, `field_*`, `move_*`, `freeze_*`, `region_*`, `return_region_two_sources`, `local_stack_escape_return`, `drop_*`, `discard_drops_temporary`, `must_consume_*`, `capture_*`, `container_pointee_borrows_and_frozen_drops`, `p1_f1_*`, `p1_f3_*` | Tests cover runtime drop flags, composite drops, owned `if`/`while`/`switch`/`for` payloads, and `for` capture ownership (`A4`) vs `catch` error captures (`doc/gig-vs-zig.md`, `doc/gig-keywords.md`). |
| 5. `scope` / `spawn` / `join` | Done: cooperative fibers by default, OS threads with `scope(io)` on `Io.Threaded` | `scope_*` (deferred start, drain on normal fallthrough, cancel on error/early `return`/`break`/`continue`, owned args & unjoined results dropped, cross-file inline IDs, cooperative `Mutex`, generic/method/slice/`noreturn` spawns), `scope_parallel_*` (>256 overflow threads, `CLONE_SETTLS` per-thread TLS, cancellation across threads, nested scopes), `spawn_*`, `task_handle_*`, `join_*`, `canonical_handler` (all 4 Example A paths on `Evented` & `Threaded`) | Suspension points are explicit (`std.lang.yieldNow`, `checkCancel`, `io.yield`): blocking OS syscalls do not suspend a fiber on their own. Thread tasks are run on Linux x86_64 (aarch64 code compiles, untested on hardware); each parallel task spawns an OS thread (256 pooled guarded stacks + dynamic overflow stacks) rather than a work-stealing pool |
| 6. Lowering, tail calls, FBIP | Partial | `deep_tail_recursion` (self tail calls), `tail_*` (incl. `tail_return_with_owned_value`, `tail_call_other_function_on_native_backend`), `with`, `region_arena_chunks` (`std.lang.Region` is a chunked arena whose first chunk lives in the caller's stack frame: a small region makes no `mmap` call); LLVM `noalias`/`readonly`/`dereferenceable` on `unique`/`frozen` references (compile-checked only: this build has no LLVM backend) | In-place storage reuse for `with` (not implemented: it rebuilds the struct field by field, and a cheap in-place variant would not be zero-copy), stack elimination of implicit regions, LLVM `!invariant.load`/`!alias.scope` (the host LLVM builder cannot attach them) and running the LLVM attributes. **Future work: tail calls to other functions on the native x86_64/aarch64/wasm back ends.** They are not disabled; they are rejected with a compile error ("Gig supports tail calls to *other* functions only on the LLVM and C back ends") while self tail calls keep working there |
| 7. `std.Io`, fibers, continuations | Partial | `fiber_manual_switch`, `fiber_guard_page_traps`, `oneshot_continuation`, `continuation_drop_cancels_unclaimed`, `continuation_parallel_claim_stress`, `continuation_double_resume`, `forged_io_and_continuation_rejected`, `main_with_init`, `scope_cancellation_and_io`, `scope_io_yield_and_external_cancel`, `scope_parallel_*` | io_uring / kqueue / Dispatch back ends, TSan runs |
| 8. Standard library | Partial: 69,064 lines across 167 `.gig` files (`2,854` lines redeemed post-Proposals 1 & 2) | `stdlib_*`, 43 per-module `test-std` cases running ~1,160 `test` blocks under `-Werror` with leak-checking `std.testing.allocator`, 41 `compiler_rt_*` programs, `std.process.Init`, `std.mem.MaybeUninit`, `std.Io.reduceWaves` | `compress`, `json`/`zon`, `tar`/`zip`, `http`/`net`, `elf`/`dwarf` readers (stack traces), `Build`, crypto curves/tls, `f80`/`f128` transcendental functions, other operating systems. aarch64 code is compile-checked only (no aarch64 executable builds yet). Full table and reasons: [doc/stdlib-port.md](doc/stdlib-port.md) |
| Proposal 1 (`F1`–`F3`, `F6`–`F14`) | Done | `p1_f1_*`..`p1_f14_*`, rounds 1–3 memory/concurrency audits (`afaa5af2`), `-Werror` CLI flag | `.wipe_on_drop` wipes pointer-backed `const`/`var` slots (not unnamed SSA temporaries); see [doc/gig-migration.md](doc/gig-migration.md) |
| Proposal 2 (checked local `var` Stage A) | Done | `local_var_*` behavior/compile-error/memory-safety/fmt cases (`9711bb82`, `e21027cc`, `5e7e632c`), 700 parallel `test-gig` cases passing | Partial writes to affine sub-places remain rejected (`P4`); container/global `var` and `&mut` remain forbidden by design |
| 9. Verification, tooling, docs, self-hosting | Partial | 700 parallel `test-gig` cases (`test/gig/runner.zig`), C-only Stage-0 bootstrap (`bootstrap.c`, `CMakeLists.txt`, `stage1/gig0-*.c.gz`, `zig build update-stage0`), 76 pure-Gig compiler modules (`95,968` lines in `src/*.gig`) building standalone `zig-out/bin/gigc` (`zig build gigc -Dno-lib`, `zig build test-compiler-gig -Dno-lib`; see [doc/compiler-port.md](compiler-port.md)), updated `doc/langref/grammar.peg`, `doc/gig-keywords.md`, `doc/zig-keywords.md`, `doc/gig-vs-zig.md`, `doc/zig-to-gig.md`, `doc/gig-migration.md` | HTML `doc/langref.html.in` rewrite, `Maker` build runner, ported tools, Stage 1-3 pure-Gig self-compilation bootstrap |

---

> **Historical Note on Sections 1–6 Below:** Sections 1–6 preserve the original Phase 0–9 bootstrap design plan written for pre-proposal Gig (zero `var` everywhere). Following **Proposal 1** ([`doc/proposals/1-simpler-language-revised-fable5.2.md`](doc/proposals/1-simpler-language-revised-fable5.2.md)) and **Proposal 2** ([`doc/proposals/2-local-var-revised4-fable5.2.md`](doc/proposals/2-local-var-revised4-fable5.2.md)), the compiler now also implements checked function-local `var` / `comptime var` (`=`, 17 `op=`, `while : (step)`, `@ptrCast(&var_place)`), array-producing `for` (`F1`), spread (`F2`), stateful fold `for` (`F3`), aggregate `join` (`F6`), update-first `with` (`F7`), `unsafe(expr)` (`F8`), `(A, B)` tuple types (`F9`), `frozen` receiver auto-borrow (`F10`), `.wipe_on_drop` (`F11`), single-source `region(...)` fn-ptr coercion (`F12`), and container header options (`F14`), while keeping **zero `&mut`**, **zero global/container `var`**, affine/linear ownership, lexical regions, and structured concurrency unchanged. For current surface rules, see [`doc/gig-vs-zig.md`](doc/gig-vs-zig.md) and [`doc/gig-migration.md`](doc/gig-migration.md).

## 1. Vision & Non-Negotiable Language Invariants

Gig keeps Zig's native compilation, explicit allocators, `comptime` metaprogramming/reflection, guaranteed tail calls, and C interoperability (behind `unsafe`), with **no garbage collector, no virtual machine, and no mandatory scheduler**. It replaces Zig's permissive aliasing, mutable variables, and manual lifetime model with compile-time verified safety:

1. **Central Concurrency-Lifetime Rule:** A spawned task must finish before any memory it borrows can be reclaimed—even when a function suspends deep inside a synchronous call chain.
2. **Lexical Regions (Implicit + Named):** Every lexical scope defines an implicit lifetime. Temporary allocations default to the innermost scope and may be stack-allocated or eliminated without requiring an arena per block. Optional named regions (`region name { ... }`) allocate into an outer scope (`connection.dupe(...)`). Any reference escaping its backing region is a compile error.
3. **Destination Passing & Borrowed Results:**
   - **Owned results** are constructed directly into caller-supplied storage via destination passing (building on Zig's existing RLS / `ret_ptr` / `sret` machinery).
   - **Borrowed results** remain tied to their source region. When multiple borrowed inputs with nested lifetimes are possible return sources, the compiler infers the shorter lifetime by default, supports optional explicit region-relation annotations for precision, and rejects any escape it cannot prove safe.
4. **Zero Mutable Variables & Deep Immutability (`freeze`):** **Every binding is immutable (`const` only).** Neither `var` nor `mut` exists in Gig—there is no variable reassignment and no mutable borrowing. `freeze(move raw)` consumes a uniquely owned value and removes write access to **all transitively reachable data**. Any surviving alias makes `freeze` a compile error. Frozen values can be safely shared across concurrent fibers without synchronization.
5. **Pure Affine Uniqueness (Functional-But-In-Place):** Moving a buffer, socket, continuation, or `unique T` value consumes the old handle (use-after-move is a compile error). In-place updates work strictly via **consume-and-return** on `unique T` values: because uniqueness proves alias count is 1 with zero live borrows, the compiler updates the underlying buffer/struct/handle **in place with no copy**. Shared borrows (`&T` / `[]T`) are strictly immutable; any live shared borrow prevents moving, consuming, updating, freezing, reallocating, or destroying the value until the borrow ends.
6. **Structured Concurrency (`scope`, `spawn`, `join`):** Every child task belongs to a lexically enclosing `scope`. Normal fallthrough at the closing `}` drains all remaining children to completion; any early exit (`try` error propagation, early `return`, `break`/`continue` to an outer label, or external `io` / parent cancellation) cancels unfinished children first and then waits in an uncancelable drain until all children finish before releasing borrowed memory or running outer cleanups.
7. **Guaranteed Tail Recursion (Stateful Loops Without `var`):** Because Gig has no mutable variables, explicitly marked tail calls (`@call(.always_tail, ...)` or dedicated tail-call syntax) are the primary mechanism for stateful loops—threading updated values and `unique` handles as arguments with guaranteed $O(1)$ stack reuse and in-place storage reuse. Tail calls must reuse stack space or fail compilation, and cannot bypass active `scope` joins, pending post-call cleanups, or local borrows.
8. **Stackful `std.Io` & One-Shot Continuations:** Modeled on Zig 0.17.1's `std.Io` (`Uring`, `Kqueue`, `Dispatch`, `Threaded`, `fiber`). Suspending a fiber produces a **one-shot affine continuation** claimed atomically by at most one event (readiness, timeout, or cancellation). Ordinary functions suspend without `async` coloring, blocking syscalls occupy OS threads, and manual stack switching works without a scheduler.
9. **Explicit `unsafe` Boundary:** Raw pointers (`*raw T`, `*raw const T`), raw-pointer stores, FFI/C calls, inline assembly, pointer casts, and memory reinterpretation require an explicit `unsafe { ... }` block or `unsafe fn`.

### Canonical Pure-Gig Examples (Zero `var`, Zero `mut`)

**Example A — Structured concurrency + pure `unique` consume-and-return:**
```gig
fn handle(io: Io, conn: unique Connection) !void {
    const conn1, const raw = try readRequest(io, move conn);
    const req = freeze(move raw);

    const user, const rules = scope lookup: {
        errdefer conn1.close(io);
        const profile = spawn loadProfile(io, req);
        const policy = spawn loadPolicy(io, req);

        const u = try join profile;
        const r = try join policy;
        break :lookup .{ u, r };
    };

    const conn2 = try respond(io, move conn1, user, rules);
    conn2.close(io);
}
```
*(Each callee taking `unique Connection` closes it via its own `errdefer` if it fails; `conn` is updated completely in place at machine-code level with zero copies and zero mutable variables.)*

**Example B — Named lexical region + consume-and-return:**
```gig
region connection {
    const conn1, const session_id = parse: {
        const c, const headers = try readHeaders(io, move conn);
        break :parse .{ c, try connection.dupe(u8, headers.session_id) };
    };

    try resumeSession(session_id);
}
```

---

## 2. Target Compiler Architecture

Starting from Zig 0.17.1's actual pipeline (`src/Zcu/PerThread.zig`), Gig introduces a decoupled frontend, explicit ownership/immutability types, structured safety markers through GIR/AIR, and a dedicated post-Sema safety checker + lowering stage before backend codegen:

```text
Source (.gig)
  │
  ▼
src/frontend/ (decoupled from host std.zig)
  ├─ tokenizer.zig        (Gig keywords; `var`, compound-assign, legacy async, and C-ptr tokens removed)
  ├─ Parse.zig / Ast.zig  (unique, frozen, move, freeze, region, scope, spawn, join, unsafe; `const`-only bindings)
  ├─ Ast/Render.zig       (canonical `gig fmt`)
  ├─ AstRlAnnotate.zig    (destination-passing / RLS tracking through new nodes & destructuring)
  └─ AstGen.zig -> Gir    (Gir.Inst.Extended opcodes for regions, scopes, unsafe, moves, shared borrows, freeze)
  │
  ▼
src/Sema.zig + src/InternPool.zig + src/Type.zig
  ├─ Comptime evaluation, generic monomorphization, inline unrolling, RLS lowering
  ├─ Strict `unsafe` context enforcement (`Block.unsafe_ctx`)
  ├─ Pure uniqueness & immutability typing (`unique`, `frozen`, `&`, `Task`, `Continuation`)
  └─ Emits Annotated AIR (preserves region/scope/spawn/join/borrow/move/unique-update/freeze markers)
  │
  ▼
src/Gig/Check.zig  ◄── Hooked in src/Zcu/PerThread.zig immediately after Sema.analyzeFnBody
  ├─ Pass A: Place, Affine Move & Linear `must_consume` Analysis (uninit, use-after-move, partial moves, loops)
  ├─ Pass B: Lexical Region & Shared-Borrow Checker (borrow-vs-move conflicts, escapes, deep freeze, fn returns)
  ├─ Pass C: Structured Concurrency Verifier (scope dominance, spawn borrow lifetimes, cancellation order)
  └─ Pass D: Tail-Call Safety Verifier (no active scope, no borrowed locals, no post-call cleanup)
  │
  ▼
src/Gig/Lower.zig + src/Air/Legalize.zig
  ├─ FBIP In-Place Reuse (unique consume-and-return & field-update storage reuse with zero copies)
  ├─ Deterministic Drop Elaboration (per-branch deaths + conditional drop flags)
  ├─ Region Allocation Lowering (stack alloc / escape elimination / scoped arena for named regions)
  ├─ Structured Concurrency Lowering (`scope`/`spawn`/`join` -> `std.Io` cancel-and-drain runtime)
  └─ Strip compile-time-only safety markers
  │
  ▼
src/Air/Verify.zig (extended with Gig invariants) -> src/Air/Liveness.zig -> Codegen
  ├─ Tier 1: LLVM (`noalias`, `readonly`, `!invariant.load`, `!alias.scope`, `sret`, `musttail`)
  ├─ Tier 2: C backend (bootstrap/portability, `gig_always_tail`) & self-hosted x86_64 (add tail calls)
  └─ Tier 3: aarch64 / wasm (with `return_call`); niche backends frozen/pruned
```

---

## 3. Core Architectural Decisions

### 3.1 Solving the Bootstrap / `std.zig` Coupling Trap
In Zig 0.17.1 (`build.zig:895-917`, `src/Zcu.zig:22-45`), the compiler binary compiles `src/main.zig` against the **host** compiler's `std` (importing `std.zig.Ast`, `std.zig.AstGen`, `std.zig.Zir`, `std.zig.BuiltinFn`), while shipping the repo's `lib/std/` for target programs. If Gig modifies `lib/std/zig/` or rewrites `lib/std/` into non-backward-compatible Gig code before decoupling, building the compiler with host Zig `0.17.1` breaks immediately.

**Decision:** In **Phase 0**, move/fork the entire frontend (`tokenizer.zig`, `Parse.zig`, `Ast.zig`, `Ast/Render.zig`, `AstRlAnnotate.zig`, `AstGen.zig`, `Gir.zig`, `Zoir.zig`, `ZonGen.zig`, `BuiltinFn.zig`, `ErrorBundle.zig`, `primitives.zig`, `number_literal.zig`, `string_literal.zig`) into **`src/frontend/`**, compiled by host Zig 0.17.1 using host Zig's `std`. This completely isolates:
- **Stage 0 compiler source (`src/`):** written in Zig 0.17.1 until Phase 9 self-hosting.
- **Target standard library (`lib/std/`):** written 100% in pure Gig from Phase 1 onward, never compiled by Zig.

### 3.2 Type System vs. Erased Local Regions (`InternPool` Design)
In `src/InternPool.zig`, types are globally interned and deduplicated across the entire compilation (`Key` at `:1964`, `Key.PtrType` at `:2052-2091`), and `PtrType.Flags` (`packed struct(u32)` at `:2063-2077`) is completely full (32/32 bits used).

**Decision:**
- **Intern in `InternPool`:** Language-visible ownership/capability qualifiers (`unique`, `frozen`, immutable `&` shared borrow, unsafe `*raw T` / `*raw const T`, `RegionHandle`, `Task(T)`, `Continuation(T)`, `unsafe fn` flag) and *parametric* function-signature region relations (compact parameter-index outlives constraints on `Key.FuncType`, hashed into `Zcu` incremental dependencies at `InternPool.zig:746`). Widen `PtrType.Flags` to `u64` (or add a dedicated capability field on `Key.PtrType`) and update `Key.hash32` (`:2832`) and `Key.eql` (`:2928`).
- **Keep OUT of `InternPool` (erased regions):** Concrete lexical region IDs (`region connection`, inner block scopes) are strictly function-local. Keeping them out of `InternPool` prevents type explosion, preserves generic monomorphization sharing (`Key.FuncInstance`), and avoids cascading incremental invalidation.

### 3.3 Why Safety Checking Runs Post-Sema on Annotated AIR
Inspecting `AstGen.zig`, `Sema.zig`, and `Air/Liveness.zig` revealed three decisive facts:
1. GIR is **not** the real control-flow graph: `Sema` evaluates `comptime` conditions, prunes dead branches, unrolls `inline for`/`inline while`, and monomorphizes generics. Checking before `Sema` produces false errors on dead branches and cannot resolve generic field types.
2. `AstGen` expands `defer` and `errdefer` onto each exit path (`AstGen.zig:2999-3071`). Under pure consume-and-return ownership, this gives exact per-exit verification: an `errdefer conn1.close(io)` scoped to the block where `conn1` is owned is verified on every error exit edge (confirming `conn1` is still `Initialized`, catching any premature `move conn1`, and catching any exit path that drops a `must_consume` linear handle without closing or transferring it!).
3. Raw Zig 0.17.1 `Air` erases lexical scopes (`dbg_var_*` are only debug hints) and `Air/Liveness.zig` tracks SSA `Air.Inst.Index` values rather than memory places (`alloc` + field/index projections).

**Decision:** Preserve structured markers (`region_begin`/`end`, `scope_begin`/`end`, `spawn`, `join`, `borrow_shared`, `move`, `unique_update`, `freeze`) through `Gir.Inst.Extended` -> `Sema` -> pre-legalization `Air`, run `src/Gig/Check.zig` per monomorphized runtime function immediately after `Sema.analyzeFnBody` (reusing `Air/Liveness.zig`'s structured two-pass CFG walker for `block`/`loop`/`repeat`/`cond_br`/`switch_br`/`try`), then perform FBIP reuse lowering and strip those markers in `src/Gig/Lower.zig` before `Air.Liveness` and backend codegen.

### 3.4 Zero Backward Compatibility Matrix (Legacy Zig Removal)
Gig will **never** support compiling traditional Zig code:

| Legacy Zig Construct | Gig Disposition | Rationale |
|---|---|---|
| `.zig` files / `build.zig` / `zig` CLI | **Hard-removed** (replaced by `.gig`, `build.gig`, `gig`) | Clean language break; no silent Zig fallback |
| `var` keyword (`var`, `comptime var`, `extern var`, `threadlocal var`), variable reassignment (`x = y`), compound assignments (`+=`, `-=`, etc.), and any `mut` / `&mut` construct | **Hard-removed from grammar** | All bindings are immutable `const`; stateful loops use guaranteed tail recursion; in-place updates use pure `unique T` consume-and-return (FBIP); C FFI globals use `unsafe` `@extern(*raw T, ...)` |
| `[*c]T` C pointers | **Hard-removed from grammar** | Implicit nullability + pointer arithmetic + aliasing |
| `suspend`, `resume`, `nosuspend`, `anyframe`, `@frame`, `@Frame`, `std.lang.Type.{frame,anyframe}`, `CallModifier.no_suspend` | **Hard-removed** | Replaced by stackful `std.Io` fibers + `scope`/`spawn`/`join` |
| Deprecated `std.builtin` alias (`lib/std/std.zig:71`) | **Hard-removed** | Use `std.lang` exclusively |
| Safe `undefined` | **Banned in safe Gig** | Eliminates uninitialized memory reads; use `MaybeUninit(T)` inside `unsafe` |
| Unconstrained `*T` aliasing | **Replaced** by `unique T` (affine owned, FBIP in-place updates), `&T` / `[]T` (strictly immutable shared borrow), and `frozen T` (deeply immutable) | Core memory safety & zero-aliasing guarantee |
| `[*]T` many-pointers, `allowzero`, pointer arithmetic | **Gated behind `unsafe`** (explicit `*raw T` / `*raw const T` / `[*]raw T` syntax) | Cannot be bounds- or lifetime-checked |
| `@ptrCast`, `@ptrFromInt`, `@constCast`, `@volatileCast`, `@alignCast`, `@addrSpaceCast`, `@fieldParentPtr`, pointer `@bitCast` | **Gated behind `unsafe`** | Breaks provenance, alignment, aliasing, or deep immutability |
| `extern fn`, `@extern`, `export`, inline `asm`, `@setRuntimeSafety(false)`, raw-pointer stores (`raw_ptr.* = val`), raw atomics/volatiles, inactive union field access | **Gated behind `unsafe`** | FFI/ABI/concurrency/UB boundaries |
| Unsafe `std.mem.Allocator` (`free(anytype)` with `@constCast`, aliasing `realloc`) | **Replaced** by region handles + affine `move`-consuming allocators | Closes UAF, double-free, and stale-alias bugs |
| Unstructured `std.Io.Future` / `std.Io.Group` / `std.Thread.spawn` | **Removed from safe API** (internalized under `unsafe` runtime) | Enforces structured concurrency invariant |

---

## 4. Phased Implementation Roadmap

### Phase 0: Repository Rebranding, Toolchain Pruning & Frontend Decoupling
**Goal:** Establish a cleanly building Stage 0 `gig` compiler binary (compiled by host Zig 0.17.1) whose frontend lives in `src/frontend/` and whose target `lib/` is completely decoupled from host Zig.

**Concrete Changes:**
1. **Decouple frontend into `src/frontend/`:**
   - Move/copy `lib/std/zig/{tokenizer,Parse,Ast,Ast/Render,AstRlAnnotate,AstGen,Zir,Zoir,ZonGen,BuiltinFn,ErrorBundle,primitives,number_literal,string_literal}.zig` into `src/frontend/` (renaming `Zir.zig` -> `Gir.zig`).
   - Update imports across `src/Zcu.zig`, `src/Zcu/PerThread.zig`, `src/Sema.zig`, `src/Compilation.zig`, `src/main.zig`, `src/fmt.zig`, `src/print_gir.zig`, `src/print_zoir.zig`, and `src/Module.zig` from `std.zig.*` to `@import("frontend/...")`.
   - Maintain the comptime enum alignment check in `src/Zcu.zig:47-57` against the decoupled `frontend/Gir.zig`.
2. **Rebrand CLI, file extensions, and build graph:**
   - `build.zig`: rename executable `"zig"` -> `"gig"` (`addCompilerStep` `:910`), install subdir `"lib/gig"`, set Gig version (`0.1.0-dev`), remove `update-zig1` (`:878-884`).
   - `build.zig.zon`: rename `.name = .gig`.
   - `src/main.zig`: rebrand usage/commands (`gig build`, `gig build-exe`, `gig test`, `gig run`, `gig fmt`, `gig ast-check`), remove `zen` and Zig-emitting `translate-c`.
   - `src/Zcu.zig`, `src/Module.zig`, `src/Compilation.zig`: accept **only** `.gig` (and `.zon`/`.gig.zon`) source files; reject `.zig` files with a clear diagnostic. Bump/replace GIR cache magic header in `src/Zcu.zig` so Zig ZIR caches are never loaded.
   - Rename `lib/zig.h` -> `lib/gig.h` (`src/codegen/c.zig`).
3. **Remove obsolete Zig bootstrap/CI/backend clutter:**
   - Remove `stage1/zig1.wasm`, `bootstrap.c` (until Gig self-hosting in Phase 9), and `.forgejo/` Zig CI workflows.
   - In `src/dev.zig` and `src/codegen.zig:30-65`, explicitly gate backends:
     - **Active:** `stage2_llvm` (Tier 1), `stage2_c` (Tier 2), `stage2_x86_64` (Tier 2), `stage2_aarch64` / `stage2_wasm` (Tier 3, gated for incremental bring-up).
     - **Frozen/Disabled:** `spork8`, `spirv`, `sparc64`, `loongarch`, `powerpc`, `riscv64` native backends (fail fast with unsupported-backend error when Gig AIR tags are present; LLVM cross-compilation still targets all architectures including `riscv64`/`aarch64`).
4. **Gig Test Harness:**
   - Add `test/gig/` (`compile_errors/`, `behavior/`, `regions/`, `concurrency/`, `tailcalls/`) wired into `test/src/Cases.zig` and a fast `zig build test-gig` step in `build.zig` (retiring Zig's legacy unsafe test corpus).

**Exit Criteria:** `zig build` builds `zig-out/bin/gig` cleanly using host Zig 0.17.1; `gig` compiles a minimal `.gig` program and rejects `.zig` files; `zig build test-gig` passes smoke tests.

---

### Phase 1: Gig Lexer, Grammar, AST, Formatter, RLS & GIR
**Goal:** Implement Gig's complete pure-uniqueness surface syntax, canonical formatter (`gig fmt`), result-location propagation, and GIR lowering—while physically deleting `var`, compound assignments, and legacy unsafe Zig syntax (with zero `mut` keyword anywhere).

**Concrete Changes:**
1. **Tokenizer (`src/frontend/tokenizer.zig`):**
   - Add keywords to `Token.keywords` (`:12-59`), `Token.Tag` (`:65-182`), and `lexeme()` (`:184`):
     `unique`, `frozen`, `move`, `freeze`, `region`, `scope`, `spawn`, `join`, `unsafe`, `raw` *(explicitly NO `mut` keyword)*.
   - **Hard-remove keywords:** `var`, `anyframe`, `nosuspend`, `resume`, `suspend`.
   - **Hard-remove compound assignment tokens:** `+=`, `-=`, `*=`, `/=`, `%=`, `&=`, `|=`, `^=`, `<<=`, `>>=`, `+%=`, `-%=`, `*%=`, `+|=` , `-|=`, `*|=`, `<<|=` (no mutable bindings exist).
2. **Parser & AST (`src/frontend/Parse.zig`, `src/frontend/Ast.zig`, `doc/langref/grammar.peg`):**
   - **Immutable-only bindings (`parseVarDeclProto` `:808-876`, `expectVarAssignStatement` `:1022-1130`, `finishAssignExpr` `:1435-1471`):**
     - Delete `.keyword_var` completely from `parseVarDeclProto` (`:810`) — **only `const` bindings exist** (locals, module-level constants, comptime constants).
     - Keep `.assign_destructure` (`:1022-1129`) strictly for multi-binding immutable initialization (`const conn1, const raw = try readRequest(io, move conn);`)!
     - Delete `assignOpNode` compound assignment operators (`:1449-1467`). Keep `=` only for `const` binding init, `const` destructuring, `_ = expr;` discard, and raw-pointer stores (`raw_ptr.* = val`, gated to `unsafe` in Phase 2).
     - Remove `while (...) : (continue_expr)` assignment-driven loop headers (stateful loops use guaranteed tail recursion; stateless `for`/`while` remain pure expressions/statements).
   - **Type expressions (`parseTypeExpr` `:1657`, `parsePtrModifiers` `:2831`):**
     - Add `unique T` and `frozen T` prefix type qualifiers.
     - Safe reference & slice types (strictly immutable): `&T` (shared immutable borrow), `[]T` (or `[]const T`, see Section 5 — shared immutable borrowed slice). Uniquely owned writable buffers use `unique OwnedSlice(T)` / `unique []T`. **Zero `&mut T` or `[]mut T`.**
     - Raw unsafe pointers: `*raw T` (writable raw pointer), `*raw const T` (read-only raw pointer), `[*]raw T`, `[*]raw const T` (only valid inside `unsafe`).
     - **Delete** `[*c]T` parsing (`:1723-1731`) and `anyframe->T`.
     - Optional explicit borrowed-return region annotation on `FnProto` (e.g. `fn pick(a: []u8, b: []u8) region(a) []u8` or `region(a, b) []u8`).
   - **Prefix & update expressions (`parsePrefixExpr` `:1636`):**
     - `&expr` (`address_of` — immutable shared borrow), `move expr` (`move`), `freeze(expr)` (`freeze`), `spawn expr` (`spawn`), `join expr` (`join`). **No `&mut expr`.**
     - Pure functional unique struct/element update expression (e.g. `with(move s, .{ .field = val })`, see Section 5) producing a `unique_update` AST node lowered to in-place storage reuse in Phase 6.
   - **Blocks & statements (`expectStatement` `:941`, `parsePrimaryExpr` `:1858`):**
     - `region <ident> { ... }` (`region_block` — introduces `<ident>` as an immutable `RegionHandle` bound to the block's lifetime).
     - `scope { ... }` (`scope_block` — structured concurrency scope).
     - `unsafe { ... }` (`unsafe_block`) and `unsafe fn` qualifier in `parseFnProto` (`:715`, `Ast.full.FnProto` `:2565`).
     - Remove `suspend`/`resume`/`nosuspend` statement/expression parsing.
   - **AST updates (`src/frontend/Ast.zig`):**
     - Add new `Node.Tag` entries, `Node.Data` / extra payloads (`PtrType`, `FnProto`), `firstToken`/`lastToken` spans, remove dead compound-assignment tags, and update error-recovery helpers (`findNextStmt` `:578`, `findNextContainerMember` `:515`).
3. **Formatter (`src/frontend/Ast/Render.zig`):**
   - Implement canonical formatting for all new AST tags and qualifiers; add round-trip parser/formatter tests for both pure-Gig examples in Section 1.
4. **Result Location Annotation (`src/frontend/AstRlAnnotate.zig`):**
   - Add `expr()` (`:130-755`) cases for `move` (consumes/propagates result ptr directly for zero-copy destination passing!), `unique_update`, `freeze`, `region_block`, `scope_block`, `unsafe_block`, `spawn`, `join`.
   - Ensure `const a, const b = ...` destructuring and `break :label expr` out of a labeled block inside a `region` propagate destination pointers cleanly.
5. **AstGen & GIR (`src/frontend/AstGen.zig`, `src/frontend/Gir.zig`, `src/print_gir.zig`):**
   - In `AstGen.varDecl` (`:3107-3250`), delete the `.keyword_var` branch (and user-facing `Scope.LocalPtr` / `alloc_comptime_mut` / mutable variable lowering); every binding lowers through the immutable `.keyword_const` path (`Scope.LocalVal` or one-time RLS `.alloc` + `make_ptr_const`).
   - Add `Scope` variants (`AstGen.zig:11121`): `region`, `conc_scope`, `unsafe_block`, updating all exhaustive `find_scope` loops (`:2250, 2361, 2476, 4718, 8308, 12901, 13194`).
   - Hook `genDefers` (`:2999`) so exiting a `region` or `scope` via block end, `break`, `continue`, `return`, or `try` emits structured exit markers **in strict LIFO order** (inner `scope_exit` before outer `defer`/`errdefer` before outer `region_exit`!).
   - Because `Gir.Inst.Tag` (`enum(u8)`) is nearly full, add new Gig instructions as **`Gir.Inst.Extended` (`enum(u16)`, `Gir.zig:1924`)** opcodes:
     `unsafe_block`, `region_begin`, `region_end`, `scope_begin`, `scope_end`, `spawn`, `join`, `move`, `unique_update`, `freeze`, `unique_type`, `frozen_type`, `raw_ptr_type`.
   - Update exhaustive switches in `Gir.zig` (`:1100-1700`) and `src/print_gir.zig`.

**Exit Criteria:** Both pure-Gig examples from Section 1 parse, format idempotently via `gig fmt`, pass `AstRlAnnotate`, and emit clean readable GIR via `gig dump-gir`. `var`, `comptime var`, `+=`, `[*c]T`, `suspend`, `resume`, `nosuspend`, and `anyframe` all fail immediately with syntax errors.

---

### Phase 2: Strict `unsafe` Boundary & Elimination of Unsafe Zig Operations
**Goal:** Enforce an airtight compile-time boundary between safe Gig and `unsafe` operations across `Sema`, builtins, and comptime evaluation.

**Concrete Changes:**
1. **`Block.unsafe_ctx` & `unsafe fn` (`src/Sema.zig`):**
   - Add `unsafe_ctx: bool = false` to `Sema.Block` (`Sema.zig:351`), modelled directly on `Block.want_safety`.
   - Propagate `unsafe_ctx` through sub-block creation (`makeSubBlock`) and reset to `false` when entering a safe function body (even if called from an `unsafe` block—only `unsafe { ... }` or `unsafe fn` body enables `unsafe_ctx`, and calling an `unsafe fn` requires `block.unsafe_ctx == true`).
   - Add `is_unsafe: bool` to `InternPool.Key.FuncType` (`src/InternPool.zig:2173`); prevent implicit coercion from `unsafe fn` pointers to safe `fn` pointers.
   - Implement `sema.requireUnsafe(block, src, operation_desc)` emitting a targeted compile error with note explaining how to wrap the boundary.
2. **Gate every unsafe Sema handler (`src/Sema.zig`, `src/Sema/reinterpret.zig`, `src/frontend/BuiltinFn.zig`):**
   - **Pointer casts & provenance:** `ptrCastFull` (`:21807`, covering `@ptrCast`, `@constCast`, `@volatileCast`, `@alignCast`, `@addrSpaceCast`), `girPtrFromInt` (`:21459`), `girFieldParentPtr` (`:24037`), `girIntFromPtr` (`:9190` — consider whether address inspection requires `unsafe` or only `ptrFromInt`; recommend gating `ptrFromInt` and raw pointer deref strictly).
   - **Memory reinterpretation:** `bitCastUnchecked` / `bitCastVal` (`:30195`, `:30221`, `Sema/reinterpret.zig`): allow safe `@bitCast` **only** between plain-old-data (POD) types containing no pointers, references, `unique`, `frozen`, `Task`, `Continuation`, or padding-exposed invalid bit patterns; require `unsafe` otherwise.
   - **Raw pointers, raw stores & arithmetic:** constructing/dereferencing `*raw T` / `*raw const T` / `[*]raw T`, raw-pointer stores (`raw_ptr.* = val` in `storePtr` `:29973`; any `.assign` statement outside `unsafe` is a compile error since safe Gig has no mutable bindings!), pointer arithmetic in `analyzeArithmetic` (`:15055`), `allowzero`, `is_volatile`.
   - **Uninitialized memory:** reject `undefined` in safe contexts (`Sema.zig:2340` and `girUndefined`); expose `std.mem.MaybeUninit(T)` whose `assumeInit` is `unsafe`.
   - **Unions:** reject direct access to untagged/extern union fields (`unionFieldPtr` `:27224`, `unionFieldVal` `:27323`) outside `unsafe`; require tagged `switch` capture in safe code (removing reliance on runtime-only `addSafetyCheckInactiveUnionField` `:26124`).
   - **FFI, linkage & inline asm:** `girExport` (`:5606`), `girBuiltinExtern` (`:25319`, e.g. `@extern(*raw T, ...)` for C global symbols), `extern fn` declarations (`:35091`), `girAsm` (`:15337`), `girFrameAddress` (`:16026`), `girRetAddr` (`:16011`), `girWasmMemoryGrow` (`:25136`), `girPrefetch` (`:25199`), C varargs (`c_va_*`).
   - **Runtime safety & unchecked traps:** gate `girSetRuntimeSafety` (`:5768`), `@disableInstrumentation`, `@disableIntrinsics`, `girUnreachable` (`:18043` — require `unsafe` for unchecked `unreachable`, keep `panic`/`@trap` safe!). *(Module-level mutable globals and `threadlocal var` are already eliminated with `var`; shared runtime state uses safe `std.atomic.Value(T)` / `Mutex(T)` backed by audited `unsafe` primitives.)*
   - **Memory intrinsics & atomics:** gate raw `girMemcpy` (`:24627`), `girMemset` (`:24890`), `girMemmove`, and raw-pointer `girAtomic*` / `girCmpxchg` (`:23226-23855`) behind `unsafe`; expose safe `unique`-consuming slice copy/fill helpers in `std.mem` (taking `unique OwnedSlice(T)` by move, updating in place, returning `unique OwnedSlice(T)`) and safe `std.atomic.Value(T)` wrappers.
   - **Comptime evaluation:** Comptime code uses immutable `const` bindings and comptime recursion/folds (no `comptime var`). Enforce `unsafe_ctx` at `comptime` too for memory reinterpretation (`Sema/reinterpret.zig`, `Sema/comptime_ptr_access.zig`) so comptime cannot forge invalid references or violate deep immutability.

**Exit Criteria:** Comprehensive `test/gig/compile_errors/unsafe_*.gig` suite proves every legacy unsafe Zig operation fails outside `unsafe` and succeeds inside explicit `unsafe { ... }` / `unsafe fn` boundaries.

---

### Phase 3: Pure Uniqueness & Deep Immutability Type System
**Goal:** Extend `InternPool`, `Type`, `Sema`, and `std.lang` reflection to represent Gig's pure uniqueness (`unique T`), immutable shared borrows (`&T`), and deep immutability (`frozen T`) cleanly—without any `mut` types and without polluting `InternPool` with local region names.

**Concrete Changes:**
1. **`InternPool` & `Type` extensions (`src/InternPool.zig`, `src/Type.zig`):**
   - Extend `Key.PtrType` (`InternPool.zig:2052-2091`): widen `Flags` (or add `capability: PointerCapability` enum: `.shared_ref`, `.frozen_ref`, `.raw_const`, `.raw_write`), preserving canonical encoding and updating `Key.hash32` (`:2832`) and `Key.eql` (`:2928`).
   - Add dedicated type keys/tags in `InternPool.Key` & `Type.zig`:
     - `unique_type: { child: Index }` (`unique T`)
     - `frozen_type: { child: Index }` (`frozen T`)
     - `region_handle_type` (type of `connection` in `region connection { ... }`)
     - `task_type: { result_ty: Index }` (`Task(T)`, affine handle returned by `spawn`)
     - `continuation_type: { resume_ty: Index }` (`Continuation(T)`, one-shot affine continuation)
   - Extend `Key.FuncType` (`:2173`) with:
     - `is_unsafe: bool`
     - `return_region_deps: RegionDeps` (compact bitmask/slice encoding explicit borrowed-return parameter dependencies, default = `.inferred_shortest_borrowed_inputs`). Ensure `Zcu` dependency hashing includes `return_region_deps` so signature lifetime edits invalidate callers during incremental compilation!
2. **Type-level rules in `src/Sema.zig`:**
   - **Copy vs. Affine classification (`Type.isAffine(zcu)`):**
     - `unique T`, `Task(T)`, `Continuation(T)`, and any struct/union/array/optional/error-union containing an affine field are **affine** (move-only).
     - Primitives, plain structs of non-affine fields, `&T`, `[]T`, and `frozen` views are strictly immutable and copyable within their region.
   - **Deep Immutability projection (`frozen T`):**
     - In `girStructFieldPtr`, `girStructFieldVal`, `girElemPtr`, `girSlice`, and `girDeref`: any field, slice element, or pointer dereference reached through a `frozen` base automatically yields a deeply-immutable (`frozen` / `&frozen`) type—even if the struct definition contains `unique` buffers or handles!
     - Prohibit `move` or `unique_update` on any projection reached through a `frozen` or shared `&` base in `Sema` (hard type error).
   - **Coercion rules (`coerceExtra`, `coerceInMemoryAllowed` `:28830`):**
     - `unique T` may be immutably borrowed via `&x`, consumed/transferred via `move x`, updated in place via `unique_update`, or permanently frozen via `freeze(move x)` -> `frozen T`.
     - Raw `*raw T` / `*raw const T` never implicitly coerces to/from `&T` or `unique T` outside `unsafe`.
   - **Method receiver sugar:** Support `conn.close(io)` where `close` takes `self: unique Connection` (consuming move) or `self: &Connection` (immutable auto-borrow checked by Phase 4).
3. **`comptime` Reflection (`lib/std/lang.zig`, `src/Builtin.zig`, `src/Sema.zig`):**
   - Update `std.lang.Type` (`lib/std/lang.zig:640`):
     - Remove `frame`, `anyframe`, and `Pointer.Size.c`.
     - Extend `Type.Pointer.Attributes` (`:711`) with `capability` (`shared`, `frozen`, `raw_const`, `raw_write`).
     - Add `Type.unique`, `Type.frozen`, `Type.task`, `Type.continuation`, `Type.region_handle`, and `Type.Fn.is_unsafe` + `Type.Fn.return_regions`.
   - Keep `Sema.girTypeInfo` (`:16145`), `girReifyPointer` (`:20049`), and `girReifyFn` (`:20138`) strictly in sync with `std.lang.Type` and `src/Builtin.zig`.

**Exit Criteria:** Type-checking, coercions, deep-immutability projections, and `@typeInfo`/`@Pointer`/`@Fn` comptime reflection work across all Gig types.

---

### Phase 4: Post-Sema Safety Checker — Pure Uniqueness, Shared Borrows, Deep Freeze & Lexical Regions
**Goal:** Build `src/Gig/Check.zig`, the heart of Gig's memory-safety guarantee, running per monomorphized runtime function immediately after `Sema.analyzeFnBody`. Eliminating `var` and `&mut` dramatically simplifies the borrow lattice: all borrows are immutable, and every update goes through consuming `unique T`.

**Hook Point:** `src/Zcu/PerThread.zig` right after `sema.analyzeFnBody` (`:3491-3551`), before `Air.Legalize` and `runCodegen` (`:4529-4583`).

**Annotated AIR Markers (pre-legalization tags added to `src/Air.zig`):**
- `gig_region_begin` (region ID, parent region ID, is_named, src_loc) / `gig_region_end` (region ID)
- `gig_scope_begin` (scope ID, enclosing region ID) / `gig_scope_end` (scope ID)
- `gig_borrow_shared` (place, region ID)
- `gig_move` (place, dest)
- `gig_unique_update` (consumed place, field/element patches -> new unique value)
- `gig_freeze` (place -> frozen value)
- `gig_spawn` (scope ID, callee, args, captured borrow list) / `gig_join` (task place)

**Sub-Pass Architecture (modelled on `src/Air/Liveness.zig`'s two-pass structured CFG walker):**

1. **Place & Projection Graph:**
   - Represent memory locations as `Place = { root: AllocOrParam, projections: []const Projection }` where `Projection = .field(u32) | .deref | .index | .payload`.
   - Two places **conflict** iff one is a prefix of the other (with `.index` treated conservatively as overlapping all indices of the same slice/array). Disjoint struct fields (`s.a` vs `s.b`) do **not** conflict—e.g. `&s.a` may remain borrowed while `move s.b` transfers a disjoint `unique` field.
2. **Sub-Pass A: Definite Initialization, Affine Moves & Linear `must_consume` Analysis:**
   - Per-place state lattice: `Uninitialized | Initialized | PartiallyMoved(field_bitmap) | Moved(move_src_loc)`.
   - Forward structured dataflow over `block`, `loop`/`repeat`, `cond_br`, `switch_br`, `try`/`try_ptr`, `br`, `ret`:
     - Reading or borrowing an `Uninitialized`, `PartiallyMoved`, or `Moved` place -> compile error with note showing where it was moved.
     - Moving an affine place (or updating it via `gig_unique_update`) transitions the old place to `Moved` (or `PartiallyMoved` on the parent struct).
     - **Linear `must_consume` check:** Any `must_consume` handle (like `Connection` or `File`) that is still `Initialized` when exiting its owning block without an explicit `close(io)` or ownership transfer -> hard compile error (zero leaked I/O handles!).
     - **Loop soundness (inspired by `Air/Liveness.zig`'s two-pass loop analysis):** Before checking a `loop` body, run a fixpoint/two-pass check so moving an outer `unique` binding inside a `for`/`while` loop is immediately rejected as "value moved in previous iteration of loop" (stateful iteration over `unique` values uses guaranteed tail recursion passing `move val` as an argument!).
     - **Branch merges:** If a place is `Moved` on one branch and `Initialized` on another, mark it `ConditionallyMoved` (illegal to read after merge, and triggers a 1-byte stack drop flag in Phase 6 so only the unmoved branch drops it!).
     - **`defer` / `errdefer` accuracy:** Because `AstGen`/`Sema` already expanded `defer`/`errdefer` bodies onto exit edges, `errdefer conn1.close(io)` is verified on each exit edge: if `conn1` was already moved before an error path that triggers `errdefer`, `Check.zig` emits a precise error pointing to both the `move` and the `errdefer`.
3. **Sub-Pass B: Lexical Region Nesting & Shared-Borrow Checker:**
   - Construct the lexical region tree `RegionId -> parent: ?RegionId` from `gig_region_begin`/`gig_region_end`, rooted at `.caller_region` (with distinct parameter regions `.param(i)` strictly outliving the function body!).
   - Track active immutable loans: `Loan = { place, origin_region, borrowed_by: set of SSA/place holders, src_loc }`.
   - **Borrow liveness:** Compute precise last-use points across the structured CFG (NLL-style backward liveness within lexical region bounds so inspecting `&conn` before consuming `move conn` never requires artificial inner blocks!).
   - **Single unified conflict rule (no mutable-borrow aliasing complexity!):**
     - Multiple concurrent shared borrows `&p` are always allowed (every borrow is strictly immutable).
     - Moving (`move p`), updating (`gig_unique_update`), freezing (`freeze(move p)`), dropping, or ending `p`'s backing region while **any** active loan overlaps `p`: compile error with notes pointing to the live borrow and its next use!
   - **Deep `freeze(move raw)` check:**
     - `raw` must be `Initialized` (no partial moves) and uniquely owned (`unique T`).
     - Active loan set must contain **zero** overlapping loans on `raw` or any reachable place (proving zero surviving aliases of any kind before sealing it as permanently deeply immutable).
     - Consumes `raw` (`Moved`) and binds the result with `frozen` deep-immutability type tied to the target region.
   - **Region escape & cross-call rules:**
     - At `gig_region_end(R)`: reject any live value whose backing region is `<= R` if it flows into an outer `block` (`break :parse`), an outer binding, or `ret`/`ret_load`.
     - **Named region allocation (`region connection { const conn1, const session_id = parse: { const c, const headers = try readHeaders(io, move conn); break :parse .{ c, try connection.dupe(u8, headers.session_id) }; }; }`):** `connection.dupe(...)` returns a slice tagged with region `connection`, which strictly outlives `parse`, so `break :parse` succeeds; returning `headers.session_id` (tagged with `parse`'s inner region) fails with `"borrowed value does not live long enough: backs region 'parse', escapes into region 'connection'"`.
     - **Function return rules:**
       - Owned return (`unique T` or value without borrowed regions): constructed directly into caller's destination (`ret_ptr`), always valid if no inner borrows are embedded inside it.
       - Borrowed return (`&T`, `[]T`, struct containing borrows):
         - Default (unannotated): return region is the **intersection (shortest lifetime)** of all candidate borrowed parameters of compatible type. At call sites, the caller binds the returned borrow to the innermost (shortest) region among the passed arguments!
         - Explicit annotation (`region(a)`): inside callee, verify returned borrow derives only from `a` (or longer-lived regions); at call sites, bind result strictly to argument `a`'s region.
         - Unprovable escape (e.g., returning a local borrow or ambiguous non-nested lifetime): hard compile error.

**Exit Criteria:** Full compile-error & behavior test suite verifying: use-after-move, partial moves, linear `must_consume` leak rejection, loop moves rejected, disjoint field borrow+move, move-while-borrowed rejected, `errdefer` + `move` interaction, `freeze` with surviving alias rejected, inner-block slice escape rejected, named-region `connection.dupe` accepted, and borrowed-return shortest-lifetime vs explicit-annotation rules.

---

### Phase 5: Structured Concurrency (`scope`, `spawn`, `join`) Verification
**Goal:** Enforce Gig's central concurrency rule: **a spawned task must finish before any memory it borrows can be reclaimed**, across normal returns, errors, early breaks, and cancellations.

**Concrete Changes:**
1. **Typing & Capture Rules for `spawn` (`src/Sema.zig` + `src/Gig/Check.zig`):**
   - `spawn expr` is only valid inside a lexically enclosing `scope { ... }` (compile error outside a `scope`).
   - Returns `Task(ResultType)` bound to that `scope`'s lifetime (`Task(T)` is affine and tagged with `scope_id` — cannot be returned from `scope` or stored in an outer region!).
   - **Argument safety check at every `spawn` (clean 3-case rule with zero `&mut`):** Each argument passed to the spawned call must satisfy one of:
     1. **Value copy** of a non-borrowing plain value (`Io` handle, integers, POD structs),
     2. **Ownership transfer (`move`)** of a `unique T` value (consumed from the parent, exclusively owned by the child—and returned back via `join` if updated in place!), OR
     3. **Deeply immutable (`frozen`) borrow** whose backing region **strictly outlives** the enclosing `scope` (safe for concurrent reads by parent and all sibling fibers—e.g. `req` in Section 1 Example A!).
   - Reject capturing non-`frozen` shared borrows or any borrow whose region does not strictly outlive `scope`.
2. **`join` Semantics:**
   - `join task_handle` consumes `task_handle` (affine — double-join is a compile error), suspends the current fiber if the child is still running, and returns `ResultType` (including any transferred `unique` handles).
   - Note: `try join profile` propagates errors from `profile`; on the error branch, control immediately hits the `scope`'s synthesized exit barrier!
3. **Unskippable Scope-Exit Cancellation & Drain Barrier (`AstGen` + `Sema` + `Check.zig`):**
   - Every exit edge leaving `scope` — normal fallthrough, `try` error, `break`, `continue`, `return`, or parent cancellation — MUST pass through `gig_scope_end(scope_id)` **before** any outer `defer`/`errdefer`, owned drop, or `gig_region_end` executes!
   - `gig_scope_end(scope_id)` runtime semantics:
     1. On any early exit (`try` error, `return`, outer `break`/`continue`) or external `io`/parent cancellation, send cancellation requests (`gig_scope_cancel`) to all unfinished children in `scope_id` (e.g., if `try join profile` fails or returns early, immediately cancel `policy`); on normal fallthrough at the closing `}`, let unjoined children run to completion.
     2. Enter an **uncancelable drain loop** waiting until **every** child fiber/thread in `scope_id` has completely finished and unwound its stack.
     3. Only after the last child finishes may control proceed to outer cleanups (e.g. `errdefer conn1.close(io)`) and release `req`'s region storage!
   - `src/Gig/Check.zig` Pass C formally verifies on the AIR CFG that:
     - Every path from `gig_scope_begin(S)` to any `br` leaving `S` or any `ret` passes through `gig_scope_end(S)`.
     - Every borrowed region used by any `spawn` inside `S` encloses `S` (`region_end` strictly post-dominates `gig_scope_end(S)`).

**Exit Criteria:** Compile-time rejection of: `spawn` outside `scope`, `Task` escaping `scope`, spawning with a borrow from inside `scope` or a shorter-lived inner block, spawning with a non-`frozen` borrow, moving the same `unique` handle into two sibling `spawn`s (or parent + child concurrently), and double `join`. End-to-end execution of Section 1 Example A under normal completion, `profile` failure, early return, and external cancellation!

---

### Phase 6: FBIP In-Place Reuse, Drop Elaboration, Region Lowering, Guaranteed Tail Calls & Codegen Optimization
**Goal:** Lower verified Annotated AIR into fast, minimal, leak-free machine code where pure `unique` consume-and-return updates run completely in place, temporary regions live on the stack, tail-recursive loops use $O(1)$ stack space, and LLVM gets maximal aliasing/immutability guarantees.

**Concrete Changes:**
1. **FBIP (Functional-But-In-Place) Reuse Lowering (`src/Gig/Lower.zig`):**
   - When `gig_unique_update` consumes a `unique T` value and updates a subset of fields/elements, lower directly to in-place stores into the consumed slot (zero struct copy, zero heap traffic)—statically sound because Phase 4 proved alias count == 1 and zero live borrows!
   - When a function takes `unique T` by move and returns `unique T` of the same layout (consume-and-return), reuse the caller's slot / `ret_ptr` directly where ABI permits so threading `unique` buffers/handles through calls and tail-recursive loops compiles to the exact same zero-copy machine code as imperative mutation.
2. **Deterministic Drop Elaboration (`src/Gig/Lower.zig` / `src/Air/Legalize.zig`):**
   - Define a clear, explicit cleanup protocol for owned types (`unique T` resources implementing `pub fn deinit(self: unique Self)` or compiler-known handles like `RegionHandle`, `Task(T)`, `Continuation(T)`).
   - Using per-branch death points (following `src/Air/Liveness.zig`'s tombstone-per-branch model), insert cleanup calls in strict reverse declaration order on every exit edge where an initialized owned place dies.
   - For `ConditionallyMoved` places (moved on only one branch of an `if`/`switch`), emit a 1-byte stack drop flag initialized to `true`, cleared on `move`, and tested at exit.
3. **Region Storage & Allocation Optimization:**
   - **Implicit lexical regions:** Fixed-size / bounded temporary allocations that never escape their block lower directly to stack `Air.alloc` (zero heap traffic, no per-block arena!).
   - **Destination-passing owned results:** Extend Zig's existing `AstRlAnnotate` + `ret_ptr` (`Air.zig:246`) + `ret_load` (`:613`) + LLVM `sret` (`llvm.zig:1715,2425`) so owned results constructed into caller storage work uniformly across all owned aggregate types (not just ABI-sret sizes).
   - **Named `region name { ... }` blocks:** Lower `gig_region_begin(name)` to a scoped `std.heap.RegionArena` (hybrid stack-buffer fast path + explicit allocator overflow) bound to `name`, and `gig_region_end(name)` to guaranteed `arena.deinit()` on every exit edge.
4. **Guaranteed Tail Calls (`Sema.zig:7426`, `Check.zig`, Backends):**
   - Preserve `@call(.always_tail, ...)` (and optionally add ergonomic `tail return f(...)` sugar—especially valuable since tail recursion is Gig's primary stateful loop construct without `var`).
   - Add **Pass D** in `src/Gig/Check.zig`:
     - Hard-reject `always_tail` inside an active `scope` (cannot skip joining children!).
     - Hard-reject `always_tail` if any argument borrows from a local stack/region allocation of the current frame (would dangle when frame is reused!).
     - Schedule all drops and `defer`s of non-borrowed local owned values strictly **before** the tail call; hard-reject if any `errdefer` or cleanup must run *after* the callee returns!
   - **Backend enforcement (fixing Zig 0.17.1 gaps):**
     - **LLVM (`src/codegen/llvm/FuncGen.zig:621,989`):** Already emits `.musttail` — verify calling-convention/signature compatibility strictly.
     - **C backend (`src/codegen/c.zig:4098`, `lib/gig.h`):** Require Clang/GCC with `__attribute__((musttail))` (fail compilation cleanly if target C compiler lacks `musttail`, or lower self-tail-recursion to a `loop`/`repeat` in `Legalize.zig`).
     - **Self-hosted `x86_64` (`src/codegen/x86_64/CodeGen.zig:176523`):** Implement real `call_always_tail` lowering (frame teardown + arg move + `jmp`), replacing Zig 0.17.1's `TODO`.
     - **Self-hosted `wasm` (`CodeGen.zig:2064`):** Emit WASM `return_call` when tail-call feature is enabled, otherwise hard-reject.
     - Hard-reject `always_tail` at compile time on any backend that cannot guarantee stack reuse.
5. **Strip Markers, Verify Invariants & Emit Optimization Metadata:**
   - Extend `src/Air/Verify.zig` to verify Gig invariants pre-lowering (no store to frozen, no unjoined scope exit, no live borrow across region end) and clean AIR post-lowering.
   - **LLVM optimization payoffs (`src/codegen/llvm.zig:2384,3935`, `FuncGen.zig:957`):**
     - Automatically emit `noalias`, `nonnull`, and `dereferenceable` on all `unique T` pointer/sret parameters (removing Zig's manual `noalias` 32-parameter `u5` bitmask limitation!).
     - Emit `readonly` on **every** safe `&T` and `frozen` parameter (since every safe borrow in Gig is strictly immutable!), plus **`!invariant.load`** / **`!alias.scope`** / **`!noalias`** metadata on loads from `frozen` memory and disjoint regions (LLVM's parameter `readonly` is shallow; metadata unlocks deep-immutability optimization!).

**Exit Criteria:** Deep tail-recursive state machines threading `unique` buffers run with $O(1)$ stack space and zero copies on LLVM, C, and x86_64; stack-only temporary regions produce zero heap allocations; LLVM IR tests confirm FBIP in-place reuse, `noalias`, `readonly`, `!invariant.load`, `sret`, and `musttail`.

---

### Phase 7: `std.Io`, Fiber Runtime & One-Shot Affine Continuations
**Goal:** Transform Zig 0.17.1's already-rich `lib/std/Io*` fiber infrastructure into a memory-safe, affine-continuation, structured-concurrency I/O runtime with optional scheduler-free stack switching.

**What Zig 0.17.1 Already Provides (Verified):**
- `lib/std/Io/fiber.zig` (323 lines): standalone 3-word `contextSwitch` inline asm (`sp`/`fp`/`pc` with full register clobbers) for `x86_64`, `aarch64`, and `riscv64`, already decoupled from any scheduler!
- `lib/std/Io/Uring.zig` (Linux io_uring), `Kqueue.zig` (BSD), `Dispatch.zig` (macOS/Apple), and `Threaded.zig` (OS thread pool) implementing `Io.VTable` (`lib/std/Io.zig`).
- Cooperative cancellation via `CancelStatus`, `CancelRegion`, `CancelProtection`, and `Io.Cancelable = error{Canceled}`.

**Gaps in Zig 0.17.1 That Gig Must Fix:**
1. Suspended fibers are raw `*Fiber` pointers (not affine — single resumption relies purely on runtime discipline).
2. Stack allocation/trampolines are duplicated across `Uring`/`Kqueue`/`Dispatch`, and `Uring.zig:256` uses an unguarded 60 MiB stack (`min_stack_size = 60 * 1024 * 1024`).
3. Structured scoping is only an unenforced library convention (`Io.Group` + `defer cancel`), and cancellation does not automatically cascade from parent fiber to child tasks outside `Group`.

**Concrete Changes:**
1. **Safe Standalone `lib/std/Io/fiber.zig` (Scheduler-Free Stack Switching):**
   - Factor stack allocation, **guard pages** (`mmap` + `mprotect(PROT_NONE)` on POSIX, `VirtualAlloc` + `PAGE_GUARD` on Windows), configurable stack sizes (e.g. default 64 KiB–256 KiB virtual reservation with lazy commit + guard page instead of 60 MiB!), and initial trampoline setup out of `Uring`/`Kqueue`/`Dispatch` into `std.Io.fiber`.
   - Wrap raw `contextSwitch` (kept inside an audited `unsafe` block) with a safe affine API:
     - `pub const Continuation(comptime ResumeArg: type)` — compiler-enforced `unique` / affine one-shot type.
     - `suspend(on_suspend)` passes a `unique Continuation(T)` to the suspension callback.
     - `cont.resumeWith(val: T)` consumes `unique Continuation(T)` by move (compile-time impossible to resume twice!).
     - `pub fn ClaimSlot(comptime T: type)` — tiny atomic one-shot holder (`tryClaim() ?unique Continuation(T)`) ensuring **only one event** (socket readiness, timeout, or cancellation) can ever claim and resume a suspended fiber!
     - Dropping an unclaimed `Continuation` triggers controlled unwinding/cancellation so fiber stacks never leak.
   - Programs needing only manual stack switching import `std.Io.fiber` directly with zero scheduler or event loop linked in.
2. **Structured-Concurrency `lib/std/Io.zig` VTable:**
   - Replace unsafe `async`/`concurrent`/`Future`/`Group` public APIs with compiler-backed structured scope operations on `Io.VTable`:
     - `scopeEnter(userdata, scope_storage)`
     - `scopeSpawn(userdata, scope_storage, task_storage, context_bytes, start_fn)`
     - `scopeJoin(userdata, scope_storage, task_storage, result_storage)`
     - `scopeCancelAndDrain(userdata, scope_storage)` (uncancelable barrier — requests cancellation of all active children and blocks/suspends until every child finishes).
   - Remove public raw `*AnyFuture` escape hatches from safe `std.Io`.
3. **Upgrade Fiber Backends (`Uring.zig`, `Kqueue.zig`, `Dispatch.zig`) & `Threaded.zig`:**
   - Port `Uring`/`Kqueue`/`Dispatch` to use `fiber.zig`'s stack allocator + guard pages + `ClaimSlot(unique Continuation)`.
   - Link each child fiber's `CancelStatus` to its enclosing `Scope` and parent fiber so canceling a parent fiber (e.g., client disconnect) automatically cascades cancellation down to every active child scope and submits io_uring/kqueue cancel operations for in-flight I/O!
   - Keep `Io.Threaded` supporting the exact same `scope`/`spawn`/`join` VTable over OS threads so applications can switch backends (`Io.Evented` vs `Io.Threaded`) without changing user code, while direct blocking syscalls remain on their OS thread.

**Exit Criteria:** Concurrent readiness-vs-timeout-vs-cancellation race stress tests confirm single-claim continuation soundness; deep synchronous call chains suspend and resume cleanly across `Uring`/`Kqueue`/`Dispatch` and `Threaded`; guard-page overflow traps cleanly; standalone manual stack-switching test compiles and runs with no scheduler.

---

### Phase 8: Pure-Gig Standard Library, Safe Allocators & C Interop
**Goal:** Rewrite the core standard library in pure Gig so safe user programs never touch unsafe primitives, while preserving explicit allocators, `comptime` genericity, and audited `unsafe` C interop.

**Concrete Changes:**
1. **Safe Allocator & Region Library (`lib/std/mem/Allocator.zig`, `lib/std/heap/`):**
   - Close all Zig 0.17.1 `Allocator.zig` safety holes (`:201, 339-480`):
     - `alloc(T, n) !unique OwnedSlice(T)` and `create(T) !unique Box(T)` return affine owned handles.
     - `free(slice: unique OwnedSlice(T))` and `destroy(ptr: unique Box(T))` **consume** ownership by move (no `anytype`, no `@constCast`, zero use-after-free or double-free).
     - `realloc`/`resize`/`remap` take `unique OwnedSlice(T)` by move and return the new `unique OwnedSlice(T)` (stale aliases impossible).
     - `RegionHandle` (exposed by `region name { ... }`) wraps `ArenaAllocator` (`lib/std/heap/ArenaAllocator.zig`) with `dupe`, `dupeSentinel`, `alloc`, `create` returning slices/references statically tagged with `name`'s lexical region—no per-item `free` needed, bulk-reclaimed on region exit!
   - Keep allocator implementations (`SafeAllocator`, `ArenaAllocator`, `FixedBufferAllocator`, `PageAllocator`, `SmpAllocator`) implemented via small audited `unsafe` core modules.
2. **Core Safe Data Structures & Synchronization:**
   - Port foundational `std` modules first (in dependency order):
     1. `std.lang`, `std.meta`, `std.math`, `std.mem`, `std.ascii`, `std.unicode`, `std.debug`, `std.testing`
     2. `std.heap` (`ArenaAllocator`, `SafeAllocator`, `FixedBufferAllocator`, `PageAllocator`)
     3. `std.Io` (`fiber`, `Threaded`, `Uring`, `Kqueue`, `Dispatch`, `File`, `Dir`, `net`, `Reader`, `Writer`, `Mutex(T)`, `RwLock(T)`, `Semaphore`, `Channel(T)`) — note: `Mutex(T)` **owns** the protected `T` and uses linear take-and-return (`take()` -> `{ unique LockGuard(T), unique T }`, `put(move guard, move val2)`, or scoped `withLock`) for exclusive in-place updates without `&mut`, while `RwLock(T)` hands out immutable `&T` read guards and linear take-and-return `unique T` write access!
     4. `std.ArrayList(T)`, `std.HashMap(K, V)`, `std.Deque(T)` (pure consume-and-return `unique` APIs lowered to in-place buffer updates, e.g. `append(move list, item) !unique ArrayList(T)`), `std.fmt`, `std.process`, `std.start`
     5. Secondary libraries (`std.json`, `std.http`, `std.crypto`, `std.compress`, `std.tar`, `std.Build` / `lib/compiler/Maker.zig`) ported incrementally thereafter.
3. **Program Entry (`lib/std/start.zig`):**
   - Build on Zig 0.17.1's `main(init: std.process.Init)` (`start.zig:786`):
     - `init.arena` -> root process `RegionHandle`,
     - `init.gpa` -> explicit safe `Allocator`,
     - `init.io` -> selectable `Io.Evented` (fiber backend) or `Io.Threaded`,
     - `main()` / `main(init: std.process.Init.Minimal)` -> zero-scheduler mode for embedded/manual-fiber programs.
4. **C Interop Boundary:**
   - Keep `extern struct` (ABI layout), `unsafe extern "c" fn`, `unsafe export fn`, and `@extern(*raw T, ...)` (for external C global symbols) so C libraries integrate natively with zero FFI marshaling overhead, strictly enclosed inside `unsafe` wrapper modules.
   - Replace legacy `translate-c` (if needed later) with a dedicated C-header binding generator that emits `unsafe extern "c"` Gig declarations using `*raw` / `*raw const` pointers.

**Exit Criteria:** Core `lib/std` compiles cleanly as pure Gig (zero unsafe code outside explicitly audited `unsafe` blocks, zero `var` or `mut`), and `gig build test-std` passes across debug and release modes.

---

### Phase 9: Verification, Tooling, Documentation & Self-Hosting
**Goal:** Achieve production-grade verification, developer tooling, language documentation, and complete independence from host Zig 0.17.1 via self-hosting.

**Concrete Changes:**
1. **Exhaustive Verification Matrix (`test/gig/`):**
   - **Memory & Lifetime Soundness (`compile_errors/`):** every negative case across affine moves, partial moves, linear `must_consume` leaks, loop moves, move-while-borrowed conflicts, `errdefer`+move conflicts, deep `freeze` alias rejections, inner-region escapes, borrowed-return escapes, and unguarded unsafe ops.
   - **Zero-Zig-Compatibility Regression Suite:** explicitly verify traditional unsafe Zig snippets—including `var`, `comptime var`, `extern var`, `+=`, variable reassignment, `[*c]T`, `suspend`/`resume`, and raw pointer aliasing—all fail to compile.
   - **Concurrency & Fiber Stress Suite:** cancellation on `try join` failure, early `return`/`break`, parent disconnect, deep call-stack suspension, readiness/timeout/cancellation one-shot continuation races, TSan + Valgrind/ASan verification, fiber stack guard-page tests.
   - **Tail-Call & FBIP Suite:** 10,000,000-step mutually/self tail-recursive state machines threading `unique` state on small stacks with zero heap copies (LLVM, C, x86_64) + compile-error tests rejecting `always_tail` inside `scope` or with borrowed locals.
   - **Destination-Passing & Optimization Tests:** verify zero-copy `sret`/RLS construction, FBIP in-place reuse, and LLVM `noalias`/`readonly`/`!invariant.load` emission.
2. **Tooling & Documentation:**
   - Port `lib/compiler/Maker.zig` (`gig build`), `lib/compiler/test_runner.zig` (`gig test`), and `src/fmt.zig` (`gig fmt`).
   - Replace `doc/langref.html.in` and `doc/langref/grammar.peg` with the official **Gig Language Reference** (covering lexical regions, immutable bindings, pure uniqueness / FBIP, deep immutability, structured concurrency, tail calls, `std.Io`, and `unsafe`).
3. **Self-Hosting (Retiring Host Zig 0.17.1):**
   - Port `src/` (including `src/frontend/`, `Sema`, `Gig/Check`, `Gig/Lower`, `Air`, `codegen`, `link`) from Zig 0.17.1 to pure Gig.
   - Bootstrap validation:
     - **Stage 0:** Host Zig 0.17.1 builds `gig0` (from last Zig-hosted `src/` commit).
     - **Stage 1:** `gig0` compiles Gig-hosted `src/` -> `gig1`.
     - **Stage 2:** `gig1` compiles `src/` -> `gig2`.
     - **Stage 3:** `gig2` compiles `src/` -> `gig3`; assert `sha256(gig2) == sha256(gig3)`.
   - Generate Gig's own minimal bootstrap artifact (WASM or C via `gig -ofmt=c`) and drop the Zig 0.17.1 host build requirement completely.

---

## 5. Open Language Decisions to Finalize Before Phase 1 Coding

Locking these surface-syntax details early avoids churn across `Parse.zig`, `Sema.zig`, and `lib/std/`:

1. **Source Extension & Build Files:** Recommend `.gig` (and `build.gig` / `build.gig.zon`) over `.cr` (avoids collision with Crystal).
2. **Lexical Rebinding of Consumed `const` Names:** With `var` and `mut` removed, consume-and-return threads values like `const conn1, const raw = try readRequest(io, move conn);`. Decide whether to allow shadowing an **already-moved** `const` binding in the same block (`const conn, const raw = try readRequest(io, move conn);` — still 100% immutable bindings, eliminates `conn1`/`conn2` numbering) or keep Zig's strict no-shadowing rule (distinct names `conn1`, `conn2`).
3. **Pure Functional Update Syntax for `unique` Values (FBIP):** Decide the surface syntax for in-place field/element updates of `unique` aggregates without `mut` — e.g. `with(move s, .{ .field = val })` vs method/struct-update syntax — lowered by `Lower.zig` to in-place slot reuse.
4. **Borrowed Slice Spelling (`[]T` vs `[]const T`):** Since Gig has no writable borrowed slices, recommend spelling immutable borrowed slices simply `[]T` (with `unique []T` / `unique OwnedSlice(T)` for uniquely owned writable buffers), reserving `const` on pointers strictly for `*raw const T` vs `*raw T` inside `unsafe`.
5. **Explicit Borrowed-Return Region Annotation Syntax:** Default = intersection (shortest lifetime) of candidate borrowed inputs. For explicit precision, recommend `fn select(a: []u8, b: []u8) region(a) []u8` (clean, no Rust `'a` sigil clutter, matches the `region` keyword).
6. **Affine Drop vs. Linear `must_consume`:** Pure memory handles (`Box`, `OwnedSlice`, `RegionHandle`, `Task`, `Continuation`) have deterministic compiler-inserted drops (`deinit` requiring no extra parameters); I/O resources whose close takes `io: Io` (`Connection`, `File`) can be marked `must_consume` (linear — compile error if any path exits without explicit `close(io)`, `errdefer`, or ownership transfer via `move`).
7. **`freeze` Syntax:** Recommend parsing `freeze(expr)` as a language keyword expression (like `sizeof` in C, avoiding `@freeze` noise while remaining unambiguous in `Parse.zig`).
8. **`spawn` / `Io` Binding:** Recommend either (a) inferring the `io: Io` argument from the spawned call's first `Io` parameter (zero ceremony, matches `Gig.md` verbatim), or (b) allowing optional `scope(io) { ... }` when a spawned pure CPU function takes no `Io` parameter.
9. **Tail-Call Surface Syntax:** Keep `@call(.always_tail, fn, args)` from Zig 0.17.1 immediately, and add ergonomic `tail return f(...)` (or `become f(...)`) sugar in Phase 6 since guaranteed tail recursion replaces all `var`-based stateful loops.

---

## 6. Key Technical Risks & Mitigations

| Risk | Concrete Impact | Mitigation |
|---|---|---|
| **Compiler-vs-stdlib circular dependency** | Editing `lib/std/` breaks compiling `src/` with host Zig 0.17.1 | Move `lib/std/zig/*` into `src/frontend/` in **Phase 0** before touching `lib/std/` |
| **`InternPool` bloat / broken incremental cache** | Encoding local region IDs in `InternPool.Key.PtrType` explodes generics and invalidates caches | Erase local regions from `InternPool`; intern only ownership/frozen flags and parametric `FuncType` outlives relations |
| **Hidden copies in pure consume-and-return** | Naive lowering of `unique T` updates/returns could copy large structs instead of mutating in place | Implement deterministic FBIP storage reuse (`gig_unique_update` + `ret_ptr` slot reuse) in `src/Gig/Lower.zig` and assert zero-copy in LLVM IR tests |
| **`errdefer` + `move` ownership handoff** | Moving a `must_consume` handle after registering `errdefer` could trigger use-after-move on error paths | Run `src/Gig/Check.zig` post-Sema on expanded exit edges so every exit path verifies exact `Initialized` vs `Moved` state |
| **Missing tail calls in self-hosted backends** | Zig 0.17.1 `x86_64`/`wasm`/`riscv64` have `TODO` for `call_always_tail` — fatal when tail recursion replaces `var` loops | Target LLVM first (has `musttail`), implement `x86_64` tail calls in Phase 6, and hard-reject `always_tail` on unsupported backends |
| **Fiber stack exhaustion / 60 MiB waste** | Zig 0.17.1 `Uring.zig:256` allocates unguarded 60 MiB stacks per fiber | Factor stack pool + `mprotect` guard pages + configurable sizes into `lib/std/Io/fiber.zig` in Phase 7 |
| **Stdlib rewrite scope creep** | Full Zig `lib/std` is hundreds of files | Freeze non-core packages; port minimal core (`lang`, `mem`, `heap`, `Io`, `fmt`, `ArrayList`, `HashMap`, `start`, `testing`) first |
