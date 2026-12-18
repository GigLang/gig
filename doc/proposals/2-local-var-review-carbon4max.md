# Review of Claude's audit and revised proposal 2: exclusive local `var`

| | |
|---|---|
| Reviews | [2-local-var-review-fable5.2.md](2-local-var-review-fable5.2.md) and [2-local-var-revised-fable5.2.md](2-local-var-revised-fable5.2.md) (Claude Fable 5.2, 2026-12-18) |
| Prior draft | [2-local-var.md](2-local-var.md) (Gemini 4 Carbon, 2026-12-18) |
| Author | Gemini 4 Carbon |
| Date | 2026-12-18 |
| Compiler state | `c79effb9` |
| Evidence | Direct verification against `src/` and `lib/std/` at `c79effb9`. Nothing was compiled or run. |
| Revision | [2-local-var-revised-carbon4max.md](2-local-var-revised-carbon4max.md) |

## 1. Verdict

1. **Claude's review (`2-local-var-review-fable5.2.md`) is accurate on every finding.** Every blocking and
   high-severity defect (`M1–M6`, `O1–O3`, `C1–C2`, `E1–E2`) checks out line-for-line against `c79effb9`. None
   of them are false positives.
2. **Claude's revised plan (`2-local-var-revised-fable5.2.md`) is a substantially stronger architecture.** In
   particular, `R1` ("one door" to the mutable slot pointer), `R2`/`A1` (evaluate indices, then RHS as a value,
   then commit), `R3` (dedicated non-exempt `var_borrow` instruction), `R4` (fail-closed loop convergence before
   program mutation), `Stage A0` checker groundwork, and deferring union payload steps, owned-field stores, and
   task borrows of `var`s to `Stage B` eliminate whole classes of bugs by construction.
3. **However, `2-local-var-revised-fable5.2.md` is not yet airtight.** Auditing its rules and verifying all 8
   items in its *"Assumed, not verified"* list (`Section 12`) against `src/Sema.zig`, `src/Type.zig`,
   `src/frontend/AstGen.zig`, `src/Gig/Check.zig`, and `lib/std/` uncovered **5 real safety and correctness
   gaps** (`R-G1` through `R-G5`), including **2 blocking soundness holes**:
   - **Assumption 8 is false in both directions (`R-G1`):** `P3` + `P4` lets safe code overwrite raw OS file
     descriptors inside `std.fs.File`, `std.fs.Dir`, and `std.process.Child` (closing arbitrary descriptors such
     as `stdin` or another thread's socket) and corrupt custom-`deinit` structs without raw pointers, while
     `girGigUniqueUpdate`'s transitive `containsRawPtr` check simultaneously rejects the revised plan's own
     `conn.bytes_sent += n` example whenever `Conn` holds an `Allocator` or `OwnedSlice`.
   - **Assumption 1 has a propagation hole on the new `var_borrow` instruction (`R-G2`):** unless `var_borrow`
     propagates `slot_origins` into both `origins` and `pointee_origins`, any helper with a `deref` return
     summary strips the variable's inner loans—reopening **both** a wild union read (`X3a`) and a **Stage A data
     race (`C1`)**.

All 5 gaps have small, clean fixes. They are specified in [2-local-var-revised-carbon4max.md](2-local-var-revised-carbon4max.md).

### Findings on `2-local-var-revised-fable5.2.md` at a glance

| # | Finding in `2-local-var-revised-fable5.2.md` | Effect | Severity |
|---|---|---|---|
| R-G1 | `P3` + `P4` misses `must_consume` & non-raw `deinit` structs (`File`, `Dir`, `Child`), while `containsRawPtr` is transitive | FD-hijack / destructor corruption in safe code; rejects `conn.bytes_sent += n` if `Conn` holds `Allocator` | blocking |
| R-G2 | `X2` / `Stage A.4` `var_borrow` omits `slot_origins` $\to$ `pointee_origins` propagation | `deref` call summary drops inner variable loans; wild union read (`X3a` bypass) and Stage A race (`C1` bypass) | blocking |
| R-G3 | `X5` relies on `Check.zig:2445` (`slot_env.depth`), but `AstGen` and `Sema` elide `Air.block`s | `&inner` from `{ var inner = 1; outer = &inner; }` or stripped `blk: { ... }` escapes dead lexical scope | high |
| R-G4 | `Stage A0.3` over-defers in-pass `gig_drop` state updates, and review finding `O3` (`conn = null`) was dropped | False borrow errors / missed loop double-drop checks; assigning `null` leaves owned optional `moved` and drop flag set | high |
| R-G5 | `A1` `wipe_on_drop` anonymous temporary has no `Scope` drop; `O2` ancestor-flag clear is unsafe once `Stage B` lands | Unwiped secret temporary if implemented naively; clearing parent flag on partial field write clobbers sibling move state | medium |

---

## 2. Verification of Claude's review findings (`2-local-var-review-fable5.2.md`)

Every finding in `2-local-var-review-fable5.2.md` was verified against `c79effb9`:

- **`M1` & `C1` (`&x` exempted via `binding_ptrs` — Confirmed, Blocking):**
  `Sema.makePtrConst` (`src/Sema.zig:3880–3889`) lowers to `.ptr_cast` over `.alloc` with identical child type.
  `Check.zig:3010–3014` (`is_make_ptr_const`) inserts that instruction into `c.binding_ptrs`, and
  `checkNoLiveBorrow` (`src/Gig/Check.zig:1748`) unconditionally `continue`s past `binding_ptrs`. Both
  `const p = &x; x += 1; return p.*;` and `spawn first(&table)` followed by `table[0] = 9;` bypass `B2`.
- **`M2` (`arr[i].f = v` checked against an orphan `fieldPlace` — Confirmed, Blocking):**
  `.ptr_elem_ptr` (`src/Gig/Check.zig:3055–3089`) records `local_slot_root` without `ptr_place` or `aliases`. A
  subsequent `.struct_field_ptr` (`Check.zig:2906, 2915`) parents its `fieldPlace` to the `.ptr_elem_ptr`
  instruction itself. `placesOverlap` (`Check.zig:1652`) walks `place_parent`, stops at `.ptr_elem_ptr`, and
  never meets a loan on `arr`. Stopping the exclusivity path at the first element step (`P5`) fixes this
  completely.
- **`M3` (`u = .{ .b = &u.a.p }` self-referential store — Confirmed, Blocking):**
  Making `X3b` (*"the assigned value must not carry a loan overlapping `P`"*) an explicit rule removes any
  ordering dependence between `checkNoLiveBorrow` and the `slot_origins` merge at `Check.zig:2458` (and catches
  the bug even when `u` is only passed on or dropped later).
- **`M4` (`.loop_switch_br` silent 16-round cap — Confirmed, Blocking):**
  `Check.zig:3456–3528` terminates `while (iter < 16)` without an error and leaves `final_out` equal to the
  pre-switch `state` initialized at `line 3448`. A 17-variable borrow rotation inside a `continue :sw` loop
  silently escapes an inner `region`.
- **`M5` (`.ref` shared across pointer captures and `make_ptr_const` semantics — Confirmed, Blocking):**
  `AstGen.zig:8699` shares `.ref` with `if`/`while`/`catch`/`switch` pointer captures (`AstGen.zig:6610, 6875,
  7526, 7721`), and `make_ptr_const` communicates compile-time slot immutability to `Sema`. Inverting the
  default (`R1`) so only the assignment commit requests the mutable slot closes every other path by construction.
- **`M6` (`a, b = .{ b, a }` and `op=` evaluation order — Confirmed, High):**
  Tuple destructuring (`AstGen.zig:1990–1997, 3758`) writes elements in place before later elements read them,
  and `assignOp` (`AstGen.zig:4022–4051`) forms `lhs_ptr` before evaluating `rhs`. Unifying all assignments
  under `A1` solves every form uniformly.
- **`O1` (`eraseMarker` mutating AIR mid-loop before convergence — Confirmed, High):**
  `Check.zig:2621` calls `eraseMarker` (`Check.zig:2075`, overwriting the AIR tag with `.dbg_empty_stmt`) during
  Pass 1 of a loop. On Pass 2 the `.gig_drop` instruction is gone—leaking ordinary `unique` values and silently
  discarding `must_consume` values.
- **`O2`, `O3`, `E1`, `E2` — Confirmed:**
  Canonical `fieldPlace` mismatch at `Check.zig:2496`, interned constant `val_ref.toIndex() != null` guard at
  `Check.zig:2492`, and preserving `errdefer for (0..done) |i| undo(i);` by dropping `V6` all check out cleanly.

---

## 3. Safety and correctness gaps in `2-local-var-revised-fable5.2.md`

### R-G1 (Blocking). `P3` + `P4` allows corrupting `std.fs.File`, `Dir`, `Child`, and non-raw `deinit` types, while breaking `conn.bytes_sent += n`

In `2-local-var-revised-fable5.2.md` (`P3` at `lines 100–105`, `P4` at `lines 106–107`, and `Assumption 8` at
`line 351`), field-assignment permission is delegated to `gigRequireSafeContainerInit`
(`src/Sema.zig:36954–36969`) and the raw-pointer check in `girGigUniqueUpdate` (`src/Sema.zig:36708–36716`).

Checking `src/Sema.zig`, `src/Type.zig`, and `lib/std/` shows **Assumption 8 fails in both directions**:

1. **Unsoundness on `must_consume` OS handles and custom-`deinit` structs without raw pointers:**
   - `gigRequireSafeContainerInit` checks only `unsafe_init`. `girGigUniqueUpdate` checks only `unsafe_init`
     and `containsRawPtr`. **Neither** checks `must_consume` or `gigLookupDeinit` (`pub fn deinit(self: unique
     Self) void`).
   - In `lib/std/`, `std.fs.File` (`lib/std/fs/File.gig:28–30`), `std.fs.Dir` (`lib/std/fs/Dir.gig:28–30`), and
     `std.process.Child` (`lib/std/process/Child.gig:30–38`) store plain integer descriptor/PID fields
     (`posix.fd_t = i32`, `?posix.fd_t`, `posix.pid_t`), contain **zero raw pointers**, and do **not** declare
     `pub const unsafe_init = true`.
   - Because struct fields in Gig have no visibility modifiers and `posix.fd_t` is plain non-owned data (`P4`),
     `P3` + `P4` allows safe user code to write:
     ```gig
     var f: unique std.fs.File = try dir.openFile("data.bin", .{});
     f.handle = 0; // Permitted by P3 + P4! Leaks real fd and closes stdin (fd 0) on `f.close()`
     f.close();
     ```
     Closing an arbitrary descriptor (`0`, or an FD concurrently opened by another thread) causes classic
     descriptor-reuse I/O corruption, and mutating `Child.id` kills/waits the wrong PID. Likewise, any struct
     with a custom `deinit` whose invariant lives over plain indices, lengths, or pool handles (without raw
     pointers) can have its destructor invariant broken from outside its module.
   - *(Note: `std.fs.File`, `std.fs.Dir`, and `std.process.Child` also lack `pub const unsafe_init = true`
     today, which means safe code can currently forge `std.fs.File{ .handle = 0 }` struct literals as well.
     `Stage A0` should add `pub const unsafe_init = true` to all three.)*

2. **Over-rejection bug from `girGigUniqueUpdate`'s transitive `containsRawPtr` (`src/Sema.zig:36708`):**
   - `girGigUniqueUpdate` calls `Type.containsRawPtr` (`src/Type.zig:176`), which recurses through **all**
     nested struct fields—including properly encapsulated standard-library handles such as `std.mem.Allocator`
     (`ptr: ?*raw anyopaque`), `std.Io`, and `std.mem.OwnedSlice(T)`.
   - Calling `containsRawPtr` in `P3` rejects the revised proposal's own motivating example
     `conn.bytes_sent += n` (`P4`, `line 107`) whenever `Conn` stores an `Allocator`, `Io`, or `OwnedSlice`!
   - What actually guards unencapsulated raw-pointer representation invariants is **`Type.hasDirectRawPtrField`**
     (`src/Type.zig:239`), not transitive `containsRawPtr` (if an inner field `conn.buf: OwnedSlice(u8)` holds a
     raw pointer, stepping *into* `conn.buf.len` checks `OwnedSlice` itself and stops there, while stepping into
     sibling `conn.bytes_sent` only checks `Conn`).

**Fix.** Outside a struct's defining file and outside `unsafe`, reject a `.field` step through struct `S` when
`S` has `unsafe_init`, `hasDirectRawPtrField(S)`, `must_consume`, **or** a custom `deinit`
(`gigLookupDeinit(S) != null`). Apply the same predicate cleanup to `girGigUniqueUpdate` (`with`), and mark
`std.fs.File`, `std.fs.Dir`, and `std.process.Child` `pub const unsafe_init = true` in `Stage A0`.

---

### R-G2 (Blocking). `var_borrow` without `slot_origins` $\to$ `pointee_origins` propagation breaks `X3a` and Stage A `C1`

In `Stage A.2` and `Stage A.4` (`lines 316, 326`), taking the address of a `var` emits a dedicated `var_borrow`
instruction rather than `make_ptr_const` (`.ptr_cast`), and `X2` (`line 158`) states only that it *"produces a
new borrow value of type `&T` or `[]T`, which carries a loan on that place"*.

Compare that with `.ptr_cast` (`src/Gig/Check.zig:3025–3033`) and `.struct_field_ptr` (`Check.zig:2920–2928`):
when borrowing from a slot `sr` (`c.localSlotRoot`), they also register `local_slot_root[inst] = sr` and merge
`state.slot_origins[sr]` (the origins and loans of values stored *inside* `sr`) into **both**
`state.origins[inst]` and `state.pointee_origins[inst]`.

Why does `pointee_origins[inst]` matter? When a helper function `fn getInner(o: &Outer) &Inner { return o.inner; }`
is analyzed, its inferred `GigReturnSummary` (`src/Gig/Check.zig:3731`) has `direct_mask = 0, deref_mask = 1`
(the returned reference borrows what `o` *points to*, not `o`'s own stack frame). At a call `getInner(&outer)`,
`Check.zig` computes the argument's dereferenced origin via `pointeeValueOrigin` (`src/Gig/Check.zig:2015`),
which reads `pointee_origins` / `slot_origins` and **strips the direct loan on `outer`**.

If `var_borrow(&outer)` records only `{ loan(outer) }` without propagating `slot_origins[outer]` into
`origins[inst]` and `pointee_origins[inst]`, `getInner(&outer)` returns an origin with **empty loans `{}`**:

1. **Wild union read in safe code (`X3a` bypassed):**
   ```gig
   const Inner = union(enum) { ptr: &[4096]u8, num: usize };
   const Outer = struct { inner: &Inner };
   fn getInner(o: &Outer) &Inner { return o.inner; } // summary: direct_mask = 0, deref_mask = 1

   var inner: Inner = .{ .ptr = &page };
   var outer: Outer = .{ .inner = &inner };          // slot_origins[outer] = { loan(inner) }
   const p: &&[4096]u8 = &getInner(&outer).ptr;      // pointeeValueOrigin(&outer) drops loan(inner)!
   inner = .{ .num = 0x41414141 };                   // X3a sees p.loans == {}: accepted!
   return p.*.*[0];                                  // wild read through 0x41414141
   ```
2. **Data race in Stage A (`C1` bypassed):**
   ```gig
   var shared: [4]u64 = .{ 1, 2, 3, 4 };
   var holder: struct { p: &[4]u64 } = .{ .p = &shared };
   scope(io) {
       const t = spawn reader(getField(&holder));    // C1 sees arg.loans == {}: accepted!
       shared[0] = 99;                               // X3a sees no live holder: accepted!
       _ = join t;
   }
   ```

**Fix.** Specify in `X2` and `Stage A.4` that `var_borrow` on variable `sr` (or a field path of `sr`) sets
`local_slot_root[inst] = sr` and merges `state.slot_origins[sr]` into **both** `state.origins[inst]` and
`state.pointee_origins[inst]` (while never inserting `inst` into `binding_ptrs` and never allowing `inst` as a
commit destination). Also ensure the retroactive `local_slot_root` propagation loop at `Check.zig:2471–2490`
remains consistent with `var_borrow` holders.

---

### R-G3 (High). `X5` relies on `Check.zig:2445`, which misses inner `{ ... }` blocks due to `Air.block` elision

`X5` (`lines 174–177`) and the `Stage A` test matrix (`line 362`) require rejecting *"a value from an inner
region or block assigned to an outer variable"*, stating *"This is the existing check at `Check.zig:2445`"*.

In `c79effb9`, `Check.zig` increments `state.depth` only at `Air.Inst.Tag.block` (`Check.zig:3199`), `cond_br`
(`3332`), `loop` (`3583`), and `gig_region_begin` (`2665`). However:

1. **Unlabeled lexical blocks `{ var inner: u32 = 1; outer = &inner; }`** do **not** emit a GIR `.block` at all
   when error-return tracing is off (`src/frontend/AstGen.zig:2861–2864`): `blockExpr` calls `blockExprStmts`
   directly in the parent `GenGir`! As a result, `inner` receives `alloc_depth == outer.depth`, and
   `Check.zig:2445` **accepts `outer = &inner;`**!
2. **Single-exit labeled blocks `blk: { var inner: u32 = 1; outer = &inner; break :blk; }`** have their
   `Air.block` **elided by `Sema.resolveAnalyzedBlock`** (`src/Sema.zig:5546–5556`) whenever
   `!need_debug_scope` (for example under `-OReleaseFast -fstrip`), making memory-safety rejection depend on
   whether debug info is stripped!

Once `inner`'s lexical block ends, `inner` is out of scope (and C codegen `src/codegen/c.zig` or stack-coloring
lifetime markers may reuse its storage; if `inner` is `unique`, its destructor has already run, which `X6`
catches, whereas for plain `copy` `var inner: u32` no `gig_drop` is emitted today!).

**Fix.** Do not rely on surviving `Air.block` instructions for `var` lifetime depth:
1. Emit a lightweight scope-exit retirement marker (`gig_var_end`, or a zero-cost `gig_drop`-style borrow check)
   at `AstGen` lexical block exit for every `var` declared in that block, running `checkNoLiveBorrow(state,
   var_slot, inst, null, "end scope of")`. If `outer` still holds `&inner` and `outer` is used after `}`,
   `outer` is live after `gig_var_end(inner)` and compilation fails regardless of `Air.block` elision!
2. Additionally, record `AstGen` lexical scope depth on `var` allocations so `slot_env.depth` reflects source
   blocks rather than optimizer-dependent `Air.block` nesting.

---

### R-G4 (High). Two subtleties in `Stage A0.3` (`gig_drop` deferral) and omitted review finding `O3` (`conn = null`)

1. **`Stage A0.3` (`lines 300–302`) cannot move all `.gig_drop` logic out of `checkBody`:**
   In `src/Gig/Check.zig:2614–2661`, `.gig_drop` performs in-pass state transitions and checks that *later
   instructions in the same pass* rely on:
   - updating `state.places[place] = .moved`, `state.dropped[place]`, and `noteParted` (`lines 2643–2645,
     2656–2658`);
   - running `checkNoLiveBorrow(state, place, inst, null, "drop")` (`lines 2634, 2655`) **only** on paths where
     `place_state` is `.initialized` or `.maybe_moved` (when `place_state == .moved`, the pre-store `gig_drop`
     in `x = step(move x)` is a no-op and must *not* check `checkNoLiveBorrow` on old loans if `step` returned
     something harmless);
   - catching outer values implicitly dropped across loop iterations via `drops_run` and `wasDropped`
     (`line 2618`).
   - **Fix:** Split `.gig_drop` into **(a) per-visit abstract transition** inside `checkBody` (updating
     `state.places`, `state.dropped`, `parted`, running `checkNoLiveBorrow` when `place_state != .moved`, and
     joining `seen_state[inst]` across visits) and **(b) post-convergence finalization** once `checkBody` returns
     for the whole function (checking `must_consume` and `in_tail` on `seen_state[inst]`, allocating
     `flag_of_place` when `seen_state[inst] == .maybe_moved`, and mutating AIR via `eraseMarker` or
     `Air.GigDrop.conditional`).

2. **Review finding `O3` (`Check.zig:2492`) was omitted from `2-local-var-revised-fable5.2.md`:**
   Claude's review (`line 325`) rightly noted that `Check.zig:2492` wraps affine re-initialization in
   `if (val_ref.toIndex() != null)`. Interned comptime constants such as `null` (`.none` / interned ref) have
   `toIndex() == null`, so after:
   ```gig
   var conn: ?unique Conn = try open();
   if (cond) close(move conn);
   conn = null; // `val_ref.toIndex() == null` -> stays `.maybe_moved`, drop flag NOT cleared!
   ```
   `conn` remains `.maybe_moved` and `Flags.stores` is never populated.
   - **Fix:** At every commit store into an affine `var` slot, run `placeRedefined(state, slot)`, set
     `state.places.put(slot, .initialized)`, and record `Flags.stores` **unconditionally** (even when
     `val_ref.toIndex() == null`).

---

### R-G5 (Medium). `F11` `wipe_on_drop` temporary wiping in `A1` and `O2` flag-clearing scope

1. **`A1` temporary wiping for `wipe_on_drop` (`Section 9`, `line 274`):**
   `2-local-var-revised-fable5.2.md` correctly requires wiping the step-2 temporary of an assignment to a
   `wipe_on_drop` variable after commit. In the compiler pipeline, ordinary `const` temporaries wipe via
   `AstGen.Scope` exit `gig_drop`s, whereas `A1`'s step-2 value is an anonymous `Air.alloc` / SSA temporary not
   bound to a lexical `Scope`. The commit lowering in `AstGen`/`Sema` must therefore explicitly materialize a
   `gig_drop` on that temporary immediately after the commit store (when `A4` in-place construction does not
   apply).
2. **`O2` flag-clearing scope (`line 231`):**
   `O2` states: *"A store into a variable clears the drop flag of the variable and of every place inside it."*
   In `Stage A` (where `P4` forbids owned partial writes, so every owned commit writes the whole variable) this
   is exact. In `Stage B` (when `x.f = new_owned_f` is added), clearing an ancestor flag on `x` while sibling
   `x.g` is still moved out would corrupt `x`'s flag! Stating `O2` precisely now—*a commit to place `P` clears
   the drop flags of `P` and every place inside `P`*—is identical in `Stage A` and stays sound in `Stage B`.

---

## 4. Verification scorecard for Section 12 ("Assumed, not verified")

All 8 assumptions listed in `Section 12` of `2-local-var-revised-fable5.2.md` were audited against `c79effb9`:

| # | Assumption in `2-local-var-revised-fable5.2.md` | Verified verdict | Source evidence at `c79effb9` |
|---|---|---|---|
| 1 | Loan tracking for owned values is complete when extended to plain data | **Mostly true — 1 blocking gap (`R-G2`)** | `Type.containsBorrow` (`src/Type.zig:358–417`) covers all non-raw `&T` and `[]T` recursively; pointer/slice/field/call instructions propagate `orig.loans`, **provided** `var_borrow` also propagates `slot_origins` into `origins` and `pointee_origins` (`R-G2`). |
| 2 | Type of a place can be computed without evaluating index expressions | **True** | Struct/tuple `.field` types and `[N]T` / `@Vector(N, T)` element types (`Type.childType`) depend solely on static container types, never runtime index values (because `P2` excludes tuple `[i]` indexing). |
| 3 | Element bounds checks cannot be disabled in safe code (`@setRuntimeSafety`) | **True** | `Sema.girSetRuntimeSafety` (`src/Sema.zig:5877–5879`) calls `sema.requireUnsafe` whenever `!want`, and `want_safety: ?bool = null` (`line 414`) keeps safety checks enabled across build modes unless `unsafe` disables them. |
| 4 | `for (arr) \|x\|` and `switch (u) \|v\|` operate on a copy taken at entry | **True** | `AstGen.forExpr` (`src/frontend/AstGen.zig:7221`) and `switchExpr` (`7720–7735`) evaluate value inputs with `.rl = .none`, emitting `.load` (`8719`) before entering the loop or switch; bare `for (arr) \|*e\|` is rejected by `Sema.girElemPtr` (`src/Sema.zig:10034`), requiring `for (&arr) \|*e\|` (which goes through `X2`). |
| 5 | A pointer to `comptime var` memory cannot reach run time | **True** | `Sema.validateRuntimeValueEx` and `isComptimeMutablePtr` (`src/Sema.zig:35438–35489`), invoked on runtime stores (`30815`) and slice/element ops (`28060`, `28604`), reject `"runtime value contains reference to comptime var"`. |
| 6 | No backend assumes `&T` targets are immutable beyond `X3` | **True** | `FuncGen.airAlloc` (`src/codegen/llvm/FuncGen.zig:5017`) and C codegen (`src/codegen/c.zig:3276`) lower `.alloc` to ordinary mutable stack `alloca`/locals and do not emit LLVM `!invariant.load` or `readonly`/`noalias` attributes that violate disjoint-liveness mutation. |
| 7 | `Stage A0` changes no verdict on today's test suite | **True once `R-G4` is applied** | Without re-initialization, `PlaceState` converges in $\le 2$ loop rounds; preserving in-pass `PathState` drop updates (`R-G4`) keeps existing verdicts identical while tightening >16-step switch loops (`M4`). |
| 8 | The predicates of `P3` (`gigRequireSafeContainerInit` + `girGigUniqueUpdate`) suffice for field assignment | **False (`R-G1`)** | Misses `must_consume` (`File`, `Dir`, `Child`) and non-raw custom-`deinit` structs, while `girGigUniqueUpdate`'s transitive `containsRawPtr` falsely rejects structs holding `Allocator` / `Io` / `OwnedSlice`. |
