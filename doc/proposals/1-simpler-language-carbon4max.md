**Executive Summary**

The migration report in `UBIDECO/gig#2` (`Feedback from zig->gig migration in decaf448`) diagnoses a **genuine, structural expressiveness gap** in Gig today—and its central thesis is independently corroborated by the standard library port inside this repository (`doc/stdlib-porting.md`, `doc/stdlib-port/crypto.md`, and `lib/std/mem.gig`):

1. **The diagnosis is accurate:** Gig's safety qualifiers (`unique`, `frozen`, `region`, `unsafe`) impose almost zero verbosity penalty, whereas removing `var`, `arr[i] = v`, and `while (...) : (step)` without pure expression-level array/fold/wave constructors forces manual index unrolling, `s0..s15` SSA chains with single-use structs, hoisted `tail return` helpers, and duplicated concurrency wave functions.
2. **It also solves an open `lib/std` blocker:** Today `lib/std/mem.gig` (`arrayGenerate`, `arrayGenerateCtx`, `arrayWith` at lines `2793–2862`) relies on an `unsafe` runtime `Scratch(T, N)` raw-pointer workaround that **(a)** fails at `comptime` (`WALL-LANGUAGE` in `doc/stdlib-port/crypto.md`), **(b)** cannot capture local variables without boilerplate context structs, **(c)** cannot propagate `try` errors, and **(d)** is unsound on `unique`/destructor-bearing element types (`@splat(f(0))` duplicates element `0` and overwrites slots without dropping).
3. **However, several proposals contain subtle grammar, safety-checker, ABI, or concurrency traps** when checked against the actual compiler pipeline (`src/frontend/Parse.zig`, `src/frontend/AstGen.zig`, `src/Sema.zig`, `src/Gig/Check.zig`, `src/Gig/Lower.zig`, `src/codegen/c/type.zig`, and `lib/std/lang.gig`). In particular:
   - **Proposal 1** assumes `Gig/Lower.zig` already drops partially initialized `0..k` array prefixes on `try` unwind—it does **not** (`Lower.zig` only drops complete `[N]T` arrays).
   - **Proposal 2** claims "zero new reserved keywords" while introducing `loop (...)`, which collides with ~15 existing `fn loop(...)` declarations across `lib/std/hash/` and `lib/std/posix.gig`, and assumes `Lower.zig`'s post-check `setupSelfTailLoop` can handle inline loops (whereas `Check.zig` runs *before* `Lower.zig` and rejects loop-back-edge moves).
   - **Proposal 3** embeds `spawn(4) ...` inside an expression reading the fold accumulator `acc` (`acc.add(try spawn(4) ...)`), which is not concurrency-sound as a general expression form, and assumes `spawn` is heap-free today (`Scope.spawnTask` currently `mmap`s 4 KiB per task).
   - **Proposal 4**'s Rust-style semicolon-omitted `{ ... expr }` conflicts with Zig/Gig's semicolon-optional block statements (`if`/`switch`/`scope`/`region`) and strict unused-value checking; unlabeled `break val;` achieves the same non-canceling exit cleanly.
   - **Proposal 5** uses `+=` (which was deleted from `tokenizer.zig`) and couples `Sema` to library `OwnedSlice` before Phase 6 FBIP in-place reuse exists—though the C-backend `unique`-tuple bug it flags is real and pinpointed below.
   - **Proposal 6**'s `@zeroize` inside `fn deinit(self: unique Self)` suffers from a **by-value copy trap** (wiping `deinit`'s parameter copy leaves caller stack slots unwiped), single-reference `region` inference largely **already works** in `Check.zig`, and runtime `io: ?std.Io = null` cannot conditionally erase `Cancelable!` from a function's return type.

---

**Proposal-by-Proposal Technical Analysis**

**1. Value-Producing `for` Array Comprehensions & `.{ ..expr }` Array Splats (~215 SLOC saved)**

- **Alignment with Gig's invariants:** **Excellent.** Preserves zero `var`, zero `&mut`, and zero safe `undefined` while turning `[N]T` initialization into a single-assignment expression.
- **Compiler pipeline fit (`Parse` $\to$ `AstRlAnnotate` $\to$ `AstGen` $\to$ `Sema`):**
  - `Parse.zig` (`expectFor` at `src/frontend/Parse.zig:1972`) already parses `for` in expression position (inherited from Zig's `for (...) |x| body else fallback`).
  - When all `for` inputs have statically known equal length `N` (`[N]T`, tuple, or `comptime`-known range `start..end`) and there is no `else` clause in value position, `Sema` can construct directly into the `[N]R` result pointer (`ret_ptr` / `Air.alloc`) in both runtime and `comptime` evaluation.
  - Evaluating `for` comprehensions at `comptime` immediately eliminates the `comptime` `arrayGenerate` limitation documented in `doc/stdlib-porting.md` (`line 119`) and `doc/stdlib-port/crypto.md` (`line 86`).
- **Critical implementation gaps & edge cases to address:**
  1. **Partial-prefix drop on `try` unwind must be built:** The issue states that *"if the body uses `try` and fails at index `k` while constructing `[N]unique T`, `Gig/Lower.zig` already knows the exact initialized prefix `0..k` to drop."* Inspection of `src/frontend/AstGen.zig:2073–2100` (`arrayInitExprPtr`) and `src/Gig/Lower.zig:221–236` (`emitDropOfValue`) shows this is **not** implemented today: `Lower.zig` only emits static reverse loops over all `0..len` elements of a fully constructed `[N]T`. To make `for (...) |x| try makeUnique(x)` memory-safe, `AstGen`/`Sema` must emit an `errdefer`-equivalent reverse cleanup loop over indices `0..k` (`k` = current loop induction index) when `R` needs runtime drop (`typeNeedsRuntimeDrop`) or `must_consume` handling, and `Check.zig` must treat the destination `[N]R` slot as initialized only after loop completion.
  2. **Interaction with `break` / `continue` and `for ... else`:** In Zig/Gig, `for (xs) |x| { ... } else default_val` is already a scalar-producing search expression. A comprehension `for` (without `else`) must **forbid** unlabeled `break` and bare `continue`, since leaving early would leave slots `k..N` uninitialized.
  3. **Splat constraints inside `.{ ... }`:**
     - `..sub_array` (`[M]T`) and `inline for (0..M) |i| expr` have `comptime`-known segment lengths `M` and can appear multiple times in a literal, even without a result type.
     - Length-inferred `..@splat(v)` requires a known target length `[N]T` via Result Location Semantics (`AstRlAnnotate.zig`) and **must be restricted to at most one inferred `..@splat(...)` per array literal** so `N - k` is uniquely determined.
     - While touching array-construction ergonomics, also fix the `**` repetition operator bug noted in `doc/stdlib-port/crypto.md:82` (`"ab" ** 3` currently fails tokenization/parsing).

---

**2. Pure Fold / Carry-Scan Loops & Inline `loop` Expressions (~210 SLOC saved)**

- **Alignment with Gig's invariants:** **Strong conceptually, but 2.1 (`scan`) and 2.2 (`loop`) need syntactic and `Check.zig` adjustments.**
- **2.1 Pure `for` Fold (`for (...) |x| : (acc = init) { next_acc }`):**
  - **Clean grammar fit:** `src/frontend/Parse.zig:2715` (`parseWhileContinueExpr`) currently rejects `:` after loop headers with `.while_continue_expr_removed`, so the `: (...)` slot is completely unused in Gig.
  - Supporting `: (acc: T = init)` (and multiple accumulators `: (a = init_a, b = init_b)`) on `for` over slices, arrays, and ranges `0..n` directly eliminates both numeric carry chains and most `tail return` helper functions (`sumFrom` in `doc/stdlib-porting.md:59`), evaluating to `init` when the sequence is empty and to the final `acc` otherwise.
- **Issues & required adjustments:**
  1. **Do NOT reserve `loop` as a keyword (Proposal 2.2):**
     - `loop` is not in `src/frontend/tokenizer.zig`. Reserving it contradicts the issue's own summary (*"without adding a single new reserved keyword"*) and **breaks ~15 existing functions named `loop`** in Gig's standard library (`lib/std/hash/cityhash.gig`, `lib/std/hash/wyhash.gig`, `lib/std/hash/xxhash.gig`, `lib/std/math/log_int.gig`, and 9 `fn loop(...)` helpers in `lib/std/posix.gig`).
     - **Better syntax (zero new keywords):** Reuse `while` with the same `: (...)` state header:
       ```gig
       const res = while (i < limit) : (i: usize = 0, out = move init) {
           if (done(i, &out)) break move out;
           continue (i + 1, step(move out));
       } else move out;
       ```
       (Or `while (true) : (i: usize = 0, out = move init) { ... }` when exiting solely via `break`.)
  2. **`setupSelfTailLoop` cannot be reused directly—`Check.zig` needs loop-carried place semantics:**
     - Proposal 2 states that `loop` *"lowers to `Gig/Lower.zig`'s exact existing `setupSelfTailLoop` pass ($O(1)$ stack `Air.loop` + `Air.repeat`, with full `Check.zig` affine move checking)"*.
     - In the actual pipeline (`PLAN.md:104–116`, `src/Gig/Lower.zig:775–864`), `Check.zig` runs **before** `Lower.zig`. `setupSelfTailLoop` only works because self-recursive `tail return` calls look like ordinary function calls + `ret` to `Check.zig`, and `Check.zig` Pass D **forbids** `tail return` inside active `region`, `scope`, or `defer` blocks.
     - By contrast, an inline `for` fold or stateful `while` *must* work inside `region`, `scope`, and `defer` blocks, and lowers to `Air.loop` + `Air.repeat` **before** `Check.zig`. Currently `Check.zig` rejects moving an outer `alloc` place inside a loop (`"value moved in previous iteration"`). Implementing affine loop-carried state (`acc: unique T`) requires teaching `Check.zig` about loop-state slots: every `continue` / iteration end must re-initialize the state slot with a fresh value, no borrow of the previous iteration's moved state may survive across the back-edge, and `break` / `try` early exits must drop any still-live loop state.
  3. **Reconsider dedicated `=>` scan syntax:** `for (...) |x| : (carry = 0) => .{ elem, next_carry }` introduces `=>` into loop headers (otherwise reserved for `switch` prongs and payload captures) and creates ordering ambiguity between `.{ elem, state }` vs `.{ state, elem }`. Once `for` comprehensions (Proposal 1), `for` folds (Proposal 2.1), and `(A, B)` tuple types (Proposal 5) exist, examine whether `scan` still warrants special syntax or whether a single uniform `: (...)` construct suffices.

---

**3. Structured Data-Parallel `spawn for` & Tuple `join` (~185 SLOC saved)**

- **3.1 Tuple & Array `join` (`join .{ spawn a(), spawn b() }`, `join tasks_arr`):**
  - **High value, low complexity.** Because `(try join spawn a()) + (try join spawn b())` awaits `a` before spawning `b`, concurrent fan-out currently forces naming `t0..tn` and `r0..rn`.
  - **Safety invariant to enforce in `AstGen`/`Sema.girGigJoin`:** All element expressions in `join .{ e0, e1, ... }` must be evaluated first into temporary handles before the first `.@"join"()` call, **and** if `try join .{ t0, t1, t2 }` fails on `t0`, the generated unwind path must explicitly cancel the enclosing `scope` (or consume/join/drop `t1` and `t2`) so `Check.zig` does not reject `t1`/`t2` as unconsumed `must_join` affine handles on the error edge (`src/Sema.zig:37884`).
- **3.2 Bounded `spawn(W) for` — Real Problem, Flawed Surface Syntax in Example:**
  - **Why the proposed syntax is unsound as written:** In the issue's snippet:
    ```gig
    return scope(io) for (points, scalars) |pt, sc| : (acc = Element.identity) {
        acc.add(try spawn(4) pt.scalarMulIo(sc, io))
    };
    ```
    `spawn(4) ...` is written as an arbitrary sub-expression inside `acc.add(...)` where the sequential accumulator `acc` is in lexical scope! If `spawn(4)` were an expression operator:
    - What prevents `spawn(4) worker(acc, pt)` (where iteration `i + 1` depends on iteration `i`'s `acc`, making 4-way concurrency impossible)?
    - What happens if two `spawn(4)` expressions or a conditional `if (c) spawn(4) ...` appear in one body?
    - What if an argument to `spawn(4)` borrows a temporary created earlier in the same loop iteration (`Check.zig` Pass C requires all `spawn` borrows to outlive the `scope`, not a single loop body)?
  - **Recommended redesign:** Make bounded wave concurrency a **loop-header modifier** rather than an interior expression operator:
    1. **Concurrent map to `[N]R` (composes with Proposal 1):**
       ```gig
       const terms = try scope(io) spawn(4) for (points, scalars) |pt, sc|
           pt.scalarMulIo(sc, io);
       ```
    2. **Concurrent map + sequential fold (strict scope separation):** Keep `acc` out of scope of the concurrent worker expression, or chain/pair the wave generator with the fold reducer so the parallel phase only sees outer scope-valid bindings plus `(pt, sc)`.
  - **Runtime bonus (`lib/std/lang.gig:1995`):** The issue claims `spawn(W) for` has *"zero heap allocation"*, whereas today `Scope.spawnTask` calls `Region.mmapAnon(4096)` **on every single `spawn`**! A structured `spawn(W) for` construct actually unlocks *true* zero-`mmap` execution: because `W` is bounded, the compiler/runtime can stack-allocate a fixed `[W]Block(Args, R)` array in the `scope` frame and recycle those `W` task blocks across waves.

---

**4. Implicit Tail Expressions in Blocks (`scope(io)`, `region`, `unsafe`) (~45 SLOC saved)**

- **Root cause confirmed in `AstGen.zig`:** In `gigScopeBlockExpr` (`src/frontend/AstGen.zig:1454–1468`), `return val;` inside `scope(io) { ... }` triggers the early-exit `gig_scope_cancel` defer (`Scope.cancel`), canceling sibling tasks, whereas `scope(io) blk: { ... break :blk val; }` exits `block_node` normally and runs `Scope.drain` without canceling.
- **Why Rust-style `{ ... expr }` (omitting `;`) is a poor fit for Zig/Gig:**
  1. **Grammar ambiguities (`src/frontend/Parse.zig:1979`):** Unlike Rust, Zig/Gig does not treat `if`/`switch`/`for` as general expressions inside blocks without semicolons in the same way, and block-bodied statements (`if (c) { ... }`, `scope { ... }`, `region r { ... }`) omit trailing semicolons. Turning the final semicolon-less expression into the block's value creates lookahead hazards (e.g. `{ if (c) { a } -x }`) and undermines Gig's strict unused-result error (forgetting `;` on the last call silently changes a `void` block's type instead of flagging an ignored return value).
  2. **Implicit `move` & drop-order subtlety:** In `region r { const x = ...; x }` or `scope { ... }`, `res` must be evaluated *before* `gig_region_end` / `gig_scope_end` (`AstGen.zig:1408–1414`, `1462–1468`) so `Check.zig` catches region/task-handle escapes, while local `unique` bindings other than `res` must drop reliably.
- **Cleaner Gig-idiomatic solution:**
  1. Allow **unlabeled `break val;`** to exit an enclosing `scope`, `region`, or `unsafe` block (when not inside an inner loop, or `break :scope val` / `break :unsafe val` using the keyword itself as an implicit label!), eliminating `blk: { ... break :blk val; }` boilerplate while keeping control flow 100% explicit:
     ```gig
     return scope(io) {
         const r_base, const r_point = try join .{ ... };
         break r_base.add(r_point);
     };
     ```
  2. Optionally allow single-expression `unsafe <expr>` (e.g. `return unsafe raw_ptr.*;`) without braces when there are no preceding statements.

---

**5. Extended `with(...)` Updates + `(A, B)` Tuple Types (~45 SLOC saved)**

- **5A. Extended `with(...)` (`[offset..][0..4] = ...` and `.bytes_sent += n`):**
  - **Lexer/Parser conflict:** `+=` and all compound-assignment tokens were intentionally removed from `src/frontend/tokenizer.zig` (`PLAN.md:207`), and `+=` in Zig/Gig would also obscure wrapping/saturating arithmetic (`+` vs `+%` vs `+|`). Furthermore, `Parse.zig:1909` currently parses the second argument of `with(target, updates)` as a standard `.{ ... }` expression, where neither `.f += n` nor `[offset..][0..4] = v` is valid syntax.
  - **Better way to solve relative field updates (zero new tokens/grammar):** In `with(move self, .{ .bytes_sent = self.bytes_sent + n })`, `AstGen` / `Sema.girGigUniqueUpdate` (`src/Sema.zig:36686`) can evaluate the `.{ ... }` update field expressions **before** performing the `gig_move` of `self` (allowing read-only borrows of `self` while computing the new field values, provided no borrow of `self` escapes into the result!). That eliminates the mandatory pre-`move` `const next = ...;` binding **and** works with `+`, `+%`, `+|`, or method calls like `self.calcNext()`.
  - **Push back on slice/array indexing inside `with` for now:**
    - `Sema.girGigUniqueUpdate` currently rebuilds structs by copying every field into a fresh `Air.alloc` (`PLAN.md` Phase 6 notes FBIP in-place storage reuse is not yet implemented). Extending `with` to `[N]T` without FBIP would silently copy the entire array on each update.
    - `OwnedSlice(T)` (`lib/std/mem.gig:2900`) is a standard library struct wrapping `*raw T`, not a built-in compiler type. Special-casing `OwnedSlice` inside `Sema` violates compiler/library layering; instead, add `pub fn setSlice(slice: unique Self, offset: usize, vals: []T) unique Self` (and `setMany`) directly to `OwnedSlice(T)` in `lib/std/mem.gig`—a ~10-line library addition that immediately eliminates `o0..o3` chaining.
- **5B. `(A, B)` Tuple Types & C-Backend `unique` Tuple Fix:**
  - **Fix the C-backend bug immediately:** Confirmed in `src/codegen/c/type.zig` (and documented in `doc/gig-keywords.md:67`):
    1. `alwaysHasLayout` (`src/codegen/c/type.zig:1188`) returns `true` for `.tuple_type` containing `gig_qual_type` (`unique`), causing `.@"fn"` lowering (`line 525`) to skip `deps.addType` registration for tuple typedefs.
    2. `fmtZigType` (`src/codegen/c/type.zig:1043, 1142`) strips `unique` via `unwrapGigQual`, causing `struct { unique T, U }` and `struct { T, U }` to collide on the same C struct typedef name.
  - **`(A, B)` tuple type sugar:** In `parseTypeExpr`, `(T)` is grouping, while `(A, B)` (2+ types, or `(A,)` for 1-tuple) is unambiguous as syntactic sugar for `struct { A, B }`. Given how central multi-value returns (`const conn1, const res = ...`) are in a zero-`&mut` language, `(A, B)` is a very ergonomic shorthand over `struct { A, B }`.

---

**6. Declarative Secret `unique` Hygiene, `frozen` Auto-Borrow & Optional `Io` (~115 SLOC saved)**

This item bundles four unrelated features with very different risk/reward profiles:

1. **Built-in `@zeroize` in `deinit(self: unique Self)` — Important Security Caveat:**
   - **Trap:** In `src/Gig/Lower.zig:178–187`, `deinit(self: unique Self)` is invoked **by value** (`Air.call`). A `@zeroize` builtin inside `fn deinit(self: unique Self) void` would only volatile-wipe `deinit`'s local parameter copy—leaving the caller's `Air.alloc` stack frame, `move` copies, and `with` temporaries **unwiped in memory**!
   - **Proper design:** If Gig provides first-class secret zeroization, it must be a **type/drop property lowered in `Gig/Lower.zig`** (emitting a volatile `@memset` on the backing `Air.alloc` place at `gig_drop` / before lifetime end, paired with `OwnedBox` or FBIP non-copying guarantees), **not** a function-body builtin on a by-value `self` parameter. Meanwhile, `Redacted` formatting boilerplate can be solved today in `lib/std/crypto` via a generic helper (`std.crypto.fmtRedacted` or `Secret(T)` wrapper) without new keywords.
2. **Auto-coercing `frozen T` to `&T`:**
   - **Method receivers (`master_sk.tweakAdd(&tweak)`):** Worth fixing immediately. `Sema.coerceInMemoryAllowedPtrs` (`src/Sema.zig:30462–30472`) *already* permits `&frozen T` $\to$ `&T` (which is sound because `&T` in Gig is strictly read-only and `Check.zig` forbids moving interior `unique` fields through `&T`, while `gigValidateSpawnParamType` independently checks `Sync` on `&T` at `spawn`). Fixing `AstGen`/`Sema.fieldCallBind` so value bindings of `frozen T` auto-reference cleanly in `master_sk.tweakAdd(...)` without `(&master_sk)` is a small bugfix/polish item.
   - **`spawn` arguments (`spawn worker(frozen_val)` where `worker` takes `&T`):** **Caution!** If `frozen_val` is passed by value where `&T` is expected inside `spawn`, the compiler cannot materialize a short-lived temporary inside an inner block of `scope`, because the spawned fiber/thread may outlive that inner block until `Scope.drain`! Either require explicit `&frozen_binding` (where `Check.zig` Pass C already verifies `frozen_binding`'s storage outlives `scope`), or hoist any materialized `frozen` slot to the enclosing `scope` frame.
3. **Single-reference `region` elision (`fn asBytes(self: &PublicKey) &[56]u8`):**
   - **Mostly already implemented!** In `src/Gig/Check.zig:1804–1817` and `1956–1998` (`computeCallReturnOrigin`), omitting `region(self)` is **already legal** and already ties the returned reference to `self` (both via `resolveCalleeSummary` and via the conservative fallback over all borrowed parameters—of which `self` is the only one).
   - The **only** current gap is function-pointer coercion (`src/Sema.zig:30303`: an unannotated `fn (&PublicKey) &[56]u8` will not coerce to `&fn (self: &PublicKey) region(self) &[56]u8`). Having `AstGen.fnProtoReturnRegionDeps` / `Sema` implicitly populate `region(p)` when a function has exactly one borrow-capable parameter `p` (and returns a borrow) closes that minor gap cleanly.
4. **Default `io: ?std.Io = null` with conditional error-set elision:**
   - **Recommend rejecting.** Zig/Gig intentionally avoids default function parameters to keep call sites explicit and function pointer types unambiguous. Worse, `std.Io` is a **runtime** vtable struct, not a `comptime` parameter: a parameter typed `io: ?std.Io` cannot change the return type between `Element` and `Cancelable!Element` when `io` is a runtime value—that would require `io: anytype` monomorphization (`@TypeOf(io) == @TypeOf(null)`), which Gig **already supports today** without language changes if a library author truly wants a single generic entry point. Keeping pure `scalarMul` separate from `scalarMulIo` is clearer for constant-time/infallible callers.

---

**Summary Evaluation Matrix & Recommended Roadmap**

| Proposal / Sub-feature | Fit w/ Gig Invariants | Implementation Scope | Recommendation |
| :--- | :--- | :--- | :--- |
| **5B (bugfix):** Fix `unique` inside tuples in `-ofmt=c` | Exact match | Small (`src/codegen/c/type.zig`) | **Do immediately (Tier 1)** |
| **6.2a & 6.3:** `frozen_val.method()` receiver auto-borrow + 1-param `region` fn-ptr default | Exact match | Small (`Sema.zig`, `AstGen.zig`) | **Do immediately (Tier 1)** |
| **5A (stdlib) & 6.1 (stdlib):** `OwnedSlice.setSlice` & `std.crypto` `Redacted` helper | Exact match | Trivial (`lib/std/mem.gig`, `crypto.gig`) | **Do immediately (Tier 1)** |
| **1:** Fixed-length `for` array comprehensions + `.{ ..expr }` / `..@splat` + `inline for` segments | High (fixes `comptime` stdlib wall too) | Medium (`Parse`, `AstRlAnnotate`, `AstGen`, `Sema`, `0..k` `errdefer` drops) | **Adopt (Tier 2 — Top Priority)** |
| **2.1 (fold):** `for (...) \|x\| : (acc = init) { ... }` pure fold | High (zero new keywords) | Medium (`Parse`, `AstGen`, `Sema`, `Check.zig` loop state) | **Adopt (Tier 2)** |
| **3.1:** Tuple/array `join .{ spawn a(), spawn b() }` | High | Small–Medium (`Sema.girGigJoin` + error-edge sibling cleanup) | **Adopt (Tier 2)** |
| **4 (revised):** Unlabeled `break val;` in `scope`/`region`/`unsafe` (instead of `{ ... expr }`) | High (avoids `;` ambiguity) | Small (`Parse`, `AstGen`) | **Adopt revised form (Tier 2)** |
| **5A (revised) & 5B:** Pre-move RHS evaluation in `with` + `(A, B)` tuple types | High (no `+=` token revival) | Small–Medium (`Parse`, `AstGen`, `Sema`) | **Adopt revised form (Tier 2)** |
| **2.2 (revised):** Stateful `while (cond) : (s = move init)` (instead of `loop` keyword) | High (avoids breaking `lib/std` `fn loop`) | Medium–Large (`Check.zig` loop back-edge affine tracking) | **Adopt revised form (Tier 3)** |
| **3.2 (revised):** Loop-level `scope(io) spawn(W) for` + stack `[W]TaskBlock` reuse | High once map/fold scopes are separated | Medium–Large (`AstGen`, `Sema`, `Check.zig`, `lib/std/lang.gig`) | **Redesign & adopt (Tier 3)** |
| **6.1 (compiler):** Place-level volatile wipe in `Lower.zig` (not by-value `deinit` `@zeroize`) | Requires FBIP / non-copy discipline | Medium (`Gig/Lower.zig`) | **Redesign before adopting (Tier 3)** |
| **4 (raw), 5A (`+=`/slice `with`), 6.4 (`?std.Io = null`):** Semicolon-omission, `+=`, default args | Conflicts with grammar / type model | High churn / semantic edge cases | **Reject / Defer** |