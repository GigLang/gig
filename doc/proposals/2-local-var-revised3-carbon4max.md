# Local `var` with one door for writes: plan v7

| | |
|---|---|
| Revises | [2-local-var-revised3-fable5.2.md](2-local-var-revised3-fable5.2.md) (v6, Claude Fable 5.2) and [2-local-var-revised2-carbon4max.md](2-local-var-revised2-carbon4max.md) (v5) |
| Reviews | [2-local-var-review-fable5.2.md](2-local-var-review-fable5.2.md) (M1–M6, O1–O3, C1, C2, E1, E2), [2-local-var-review-carbon4max.md](2-local-var-review-carbon4max.md) (R-G1 to R-G5), [2-local-var-review2-fable5.2.md](2-local-var-review2-fable5.2.md) (N1 to N4), [2-local-var-review2-carbon4max.md](2-local-var-review2-carbon4max.md) (V4-G1 to V4-G5), [2-local-var-review3-fable5.2.md](2-local-var-review3-fable5.2.md) (S1, D1, D2), [2-local-var-review3-carbon4max.md](2-local-var-review3-carbon4max.md) (V6-G1 to V6-G5) |
| Earlier plans | [v1](2-local-var-initial-carbon4max.md), [v2](2-local-var-revised-fable5.2.md), [v3](2-local-var-revised-carbon4max.md), [v4](2-local-var-revised2-fable5.2.md) |
| Author | Gemini 4 Carbon |
| Date | 2026-12-18 |
| Compiler state | `136dadbd` (`ZIR` $\to$ `GIR` rename; line numbers match `c79effb9`) |
| Evidence | Reading of the sources only (`src/`, `lib/`, `test/`). Nothing was compiled or run. Section 12 lists what still rests on untested assumptions. |

This is a complete, self-contained specification; it does not need the earlier plans beside it. It keeps the surface of v1 and the architecture of v6 (`R1–R8`, `D1`, `D2`, `Stage A0 -> Stage A -> Stage B`), and folds in the five safety and correctness fixes from [2-local-var-review3-carbon4max.md](2-local-var-review3-carbon4max.md) (`V6-G1` to `V6-G5`). Section 2 lists every difference from v6.

## 1. Design rules

- **R1. One door for writes.** In safe code the storage of a variable is written by the commit step of an assignment (`R2`) and by nothing else: safe code never obtains a mutable pointer (`*T`, `[]mut T`, `*raw T`, `[]raw T`) and never writes through a raw pointer. Every other mention of a variable in safe code is a *use by name*, handled like a mention of a constant today except that no pointer to a variable is exempt from the loan check (`X2`). `unsafe` code has a second door, a mutable raw pointer (`U1`); the checker does not follow what goes through it, and the author answers for it (`U3`).
- **R2. Evaluate, then commit.** An assignment first evaluates everything it needs, to values. Then it writes. No user expression runs between the moment a place is located and the moment it is written. The variable's storage is never where the new value is built.
- **R3. Every pointer to a variable names the variable and carries a loan.** What is true of the variable (moved, missing a part) is true of every access through the pointer, and an assignment sees every pointer that may still be used—including pointers to the payload of an optional or error union that the variable holds.
- **R4. The checker changes the program only after it has converged, and it fails closed.** Loop analysis runs to a fixed point. If it cannot finish, that is a compile error.
- **R5. Tasks see no mutable storage** (stage A). What a task can borrow is what it can borrow today.
- **R6. Owned values are replaced whole** (stage A). A part of a variable can be assigned only if the part is plain data.
- **R7. One mechanism per rule.** Where the compiler already decides a question (who may build or update a struct, how deep a block is, what a binding pointer means, when a place is new, what requires `unsafe`), this plan uses that mechanism and repairs it at its source.
- **R8. No name of the old value survives an assignment.** What still refers to the value that a place held is either a pointer to it (a loan, `R3`) or a copy of an owned value (a *second name*, `X3c`, including any spilled slot or binding pointer of that copy). An assignment is rejected while either may still be used.

What stays true from today's Gig: a shared reference never sees its target change (`G1`); a call in safe code cannot change the storage of its arguments (`G2`); there is no mutable state outside function bodies (`G3`); every variable is initialized (`G4`); an owned value is destroyed exactly once, or consumed on every path when it is `must_consume` (`G5`); tasks are free of data races (`G6`).

## 2. What differs from v6

| Rule in v6 | Here (v7) | Reason ([third review](2-local-var-review3-carbon4max.md)) |
|---|---|---|
| `X3c` (`Stage A.4`): leave out `local_slot_root` | Leave out only the root slot of `P` itself and non-`binding_ptrs` pointers into that slot (`localSlotRoot(inst) == var_slot_of_P`); check raw `isLiveAfterDrop` without `holderDropStillActive` | `V6-G1`: `Sema.zirRef` spills (`gig_spill_allocs`) put `alloc_spill` and `ptr_spill` into **both** `binding_ptrs` and `local_slot_root`, letting `&(@as(unique Buf, x))` use-after-free in Stage A |
| `Stage A0.2` & `I1`: `placeOf` only on payload pointers & `try_ptr`; `I1` only on moving `.load`s | `placeOf` checks `ptr_place` before and after `resolveRoot`, and replaces `resolveRoot` on value payloads/casts (`Check.zig:3005`), `is_const_spill` (`2426`), `.load` (`2526`), and `try_ptr` (`3384`); `I1` asserted in `consumeIfAffine` (`1785`) that `root` is a registered place | `V6-G2`: `.agg_field_val` uses `ptr_place` without `aliases`; `if (s.opt) \|v\| consume(move v)` and `s.buf.append(1)` after `&s.field` double-free today and bypass `X3c` and v6's `I1` |
| Assumed all pointer casts & memory writes require `unsafe` | `Stage A0` adds `requireUnsafe` to `girPtrCastNoDest` (`Sema.zig:22879`), forbids `@constCast` from making non-raw mutable pointers, and requires `unsafe` in `girMemcpy` (`25105`) and `girMemset` (`25368`) on raw pointers | `V6-G3`: `@memset(@constCast(&x), 0)` and `@memcpy(@constCast(&x), &y)` compile in safe code without `unsafe` today and in Stage A |
| `U1–U2` (`Stage A.2–A.4`): `AstGen` marks `V3`; `Sema` resolves root to slot; `Check` skips before cast branch | `AstGen` enters `U1` only when `flags.ptr_cast` is set; `Sema` checks `P2` on every step of `&place`, defines mutable raw target via `dest_info.gig_flags.is_raw and !dest_info.flags.is_const` (covering `[]raw U`), and checks `V3` after resolving `dest_ty`; `Stage A0` tightens `is_make_ptr_const` (`3010`); `Check` runs `checkNotMoved` (`3002`) before skipping link/loan | `V6-G4`: prevents `@ptrCast(&s.len)` / `&u.a` / `&frozen_var.x` without `@constCast`, handles `[]raw U`, avoids suppressing `V3` on `const r: &U = @ptrCast(&x)`, and rejects `@ptrCast(&s.f)` after `move s.f` |
| `Stage A.3` records `alloc_mut` & `alloc_inferred_mut`; `Check.zig:2492` guard lifted in `Stage A.4` | `Stage A.3` also records aligned `var` slots in `girAllocExtended` (`!small.is_const`); `Check.zig:2492` `val_ref.toIndex() != null` guard lifted in `Stage A0.6` | `V6-G5`: `var buf align(16)` goes through `girAllocExtended`; `continue :sw .done` stores an interned constant in `Stage A0` |

Everything else in v6 is kept unchanged: `V1–V4`, `P1–P5` (including `D1`), `A1–A3` (no `A4`, with `W5`), `X1`, `X4–X6`, `U3`, `L1–L4`, `O1`, `O3–O6`, `C1–C3`, the four `lib/std` `unsafe_init` markers, and the stage split.

## 3. Surface

### 3.1 Declarations

```gig
var sum: u64 = 0;
var carry = @as(u64, 0);
var words align(16): [80]u32 = @splat(0);
comptime var i: usize = 0;
var a: u32, const tag = nextPair(seed);       // declarations in a destructuring
```

- **V1.** `var` declares a local in a function body, a `test`, or a `comptime` block. It is not allowed at container level, on a parameter, on a field, or on a capture.
- **V2.** An initializer is required. `undefined` requires `unsafe`, as for `const`.
- **V3.** A variable that is never assigned (and never taken through `U1` as a mutable raw pointer) after its declaration is a compile error (`"local variable is never mutated; consider using 'const'"`). Unused variables and shadowing are errors as for constants. A variable cannot be named from inside a nested container declaration.
- **V4.** `comptime var` behaves as in Zig. The checker of section 5 runs on run-time code; at compile time the evaluator checks every access itself.

A deferred statement reads a variable when it runs, not when it is written:

```gig
var done: usize = 0;
errdefer for (0..done) |i| undo(i);
while (done < n) : (done += 1) try step(done);
```

### 3.2 Places

A place is what can stand on the left of an assignment:

```
Place     <- VariableName PlaceStep*
PlaceStep <- '.' FieldName / '[' Expr ']'
```

- **P1.** The name is a `var` of the current function.
- **P2.** A `.name` step selects a field of a struct or tuple (without dereferencing a pointer). A `[i]` step selects an element of an array or a vector. Nothing else is a step. Not places: `p.*`, a slice element, `s.len` and `s.ptr` of a slice, `opt.?`, a field of a union. A slice is shortened with `s = s[a..b]`. A union or optional is assigned as a whole (`u = .{ .other = v }`, `opt = null`). A step does not go through a value of `frozen` type: a sealed value is replaced, not edited.
- **P3.** A field assignment adds no power (`D1`). A field step through a struct `S` is allowed where the long form of the assignment is allowed:
  - **Build**, always: `gigRequireSafeContainerInit` (`Sema.zig:36954–36969`). `unsafe` is required if `S` declares `unsafe_init`, and, outside the file that defines `S`, if one of its fields exposes a raw pointer (`hasExposedRawPtr`).
  - **Change**, when the value stepped through is owned: in addition, what `with` requires (`Sema.zig:36707–36716`). Outside the file that defines `S`, `unsafe` is required if `S` contains a raw pointer at any depth (`containsRawPtr`).

  A tuple has no defining file, and the literal predicate alone applies to it. `with` and the commit share one helper for *Change*.
- **P4.** Stage A: the type of the location that the last step selects is not owned. The variable itself may be owned (`conn.bytes_sent += n` on `unique Conn`). An owned field is replaced with `with`.
- **P5.** For the exclusivity rule, the place of an assignment is the variable followed by its leading field steps, stopping before the first element step (`m.rows[i].x = v` has place `m.rows`).

### 3.3 Assignment

```gig
place = expr;
place op= expr;                    // =, +=, +|=, +%=, -=, -|=, -%=, *=, *|=, *%=, /=, %=, <<=, <<|=, >>=, &=, ^=, |=
place0, _, const c, var d = expr;  // places, discards, and declarations can be mixed
while (cond) : (i += 1) body       // the continue step is an assignment or a block
```

Assignments are statements. The continue step runs after the body and on `continue`, not on `break`.

`for (arr) |x|`, `if (opt) |v|`, and `switch (u) |v|` capture a copy. For plain data the copy is independent; for an owned value it is a second name (`X3c`), and `move` takes ownership instead. Pointer captures (`|*e|`) are uses by name (`X2`).

## 4. What an assignment does

- **A1. Order.**
  1. The index expressions in the places are evaluated left to right, each once, and bounds-checked.
  2. The right-hand side is evaluated to a value. Its result type is the type of the place, known without evaluating the place. The variable's storage is never the result location.
  3. Commit. For each target, left to right: a declaration is initialized; `_` discards; for a place, when it is a whole variable that is owned, what it still owns is destroyed (`O1`), then the value is stored with one store. If the value of step 2 lived in a temporary of a `wipe_on_drop` type, that temporary is wiped (`W5`).
- **A2.** `p op= e` means `p = p op e`, with the index expressions of `p` evaluated once. The read of `p` precedes `e`, and overflow / division-by-zero checks happen in step 2.
- **A3.** In stage A the commit performs no fallible checks; only the destructor of `O1` can run there, receiving the old value by value before the whole variable is overwritten.

There is no `A4` in-place result-location rule: the frontend always builds step 2 in a value temporary and leaves copy elision to the backend optimizer (`review3`, 2.3).

## 5. Uses by name, loans, second names, and exclusivity

One sentence: **a variable, or a part of it, cannot be assigned while something that refers to its old value can still be used.**

- **X1.** Every variable is a place for the checker, whatever its type (including aligned variables created via `girAllocExtended`, `V6-G5a`). Its fields are places inside it. Elements are not places (`P5`).
- **X2. Use by name.** Outside the commit (and outside a `U1` mutable raw cast), every mention of a variable that needs an address yields `&T` or `[]T`. This covers reads (`x.f`, `x[i]`), `&x`, `&x.f`, `&x[i]`, `x[a..b]`, array-to-slice coercion, method receivers, pointer captures, and payload unwraps `opt.?` and `try eu`. It shares the constant binding-pointer path (`Check.zig:2886–2950`, `2986–3053`, `3371–3404`), with one difference:
  1. **It names the variable's place.** Every pointer and value projection links to the canonical place of its operand via `placeOf` (checking `ptr_place` both before and after `resolveRoot`, `V6-G2`), covering casts, field pointers, `.agg_field_val` value unwraps and spills (`Check.zig:2426, 3005`), payload pointers (`3018–3047`), `.load` (`2526`), and `try_ptr` (`3384`).
  2. **A move by name goes through it** (`owned_slot_ptrs`), while moves through external `&T` references remain errors.
  3. **It carries the loans of what is stored in the variable** (`local_slot_root`, `slot_origins` $\to$ `origins` and `pointee_origins`), including on `try_ptr`.
  4. **It carries a loan on the place it points to** (stopping at the array for element steps).
  5. **The difference: it is never added to `binding_ptrs`.**

  **I1.** Every move in `consumeIfAffine` (`Check.zig:1785`) resolves `root = placeOf(state, idx)` to a registered place (`state.places.contains(root) or c.place_parent.contains(root)`). Violating this is an internal compiler error (`V6-G2`).
- **X3.** An assignment to a place `P` (with root variable slot `S`) is rejected when:
  - **(a)** a value that carries a loan overlapping `P` may still be used after the assignment; or
  - **(b)** the assigned value carries a loan overlapping `P`; or
  - **(c)** a second name of a value in a place overlapping `P` may still be used after the assignment.

  Two places overlap when they are the same or one is inside the other.

  A **second name** is an unmoved copy of an owned value (`.load` at `Check.zig:2527`, `.agg_field_val` at `2967`/`2973`, `.optional_payload` / `.unwrap_errunion_payload` / `.wrap_optional` / `.wrap_errunion_payload` / `.bit_cast*` at `3046`), **together with any `gig_spill_allocs` slot (`2427`) and `binding_ptrs` pointer (`3014, 3046`) created to take that copy's address** (`V6-G1`). For `(c)`:
  - the checker walks every instruction whose `placeOf` overlaps `P`, leaving out **only** `S` itself and non-`binding_ptrs` pointers into `S` (`c.localSlotRoot(inst) == S and !c.binding_ptrs.contains(inst)`), which belong to `(a)`;
  - it rejects if any remaining instruction is live after the commit in `live_after_normal` **or** in `live_after_drop` (tested directly, **without** `holderDropStillActive`, because `O2` makes `P` initialized again so a trailing `gig_drop` on an earlier second name would fire on the old bytes).
- **X4.** Loans travel through calls, aggregates, and `slot_origins` (`Check.zig:2458`) as today (conservatively unioned across assignments in stage A).
- **X5.** A value assigned to a variable must be valid at the variable's declaration depth, active regions, and active scopes (`Check.zig:2445`). Two rules make this hold across all build modes:
  1. `Sema.addDbgVar` (`Sema.zig:6005, 6028`) sets `need_debug_scope` for named runtime locals before checking `strip`, and `Sema.inlineCall` (`Sema.zig:7509–7514, 7612`) keeps its block whenever `!block.isComptime() and !block.is_typeof` (using `.dbg_inline_block` when unstripped and `.block` when stripped).
  2. **B1:** Every backend keeps a local's stack storage valid until its function returns.
- **X6.** Moving, freezing, or destroying a borrowed value remains an error and sees all `X2` loans.

### 5.1 `unsafe` code: a raw pointer to a variable

In safe code, no cast can strip `const` (`girPtrCastNoDest` requires `unsafe` and rejects `@constCast` on non-raw pointers, `V6-G3`), and `@memcpy`/`@memmove`/`@memset` on raw pointers require `unsafe` (`V6-G3`). In `unsafe` code, `@ptrCast(&place)` provides the raw write door (`D2`):

```gig
var words: [80]u32 = @splat(0);
unsafe {
    const w: [*]raw u32 = @ptrCast(&words);      // U1
    schedule(w, block, 0);
}
const first = words[0];                          // U2.3
```

- **U1. The form.** In `unsafe` code, a pointer cast chain containing `@ptrCast` applied directly to `&place`, where every step of `place` satisfies `P1` and `P2` and where `dest_info = dest_ty.ptrInfo(zcu)` is a mutable raw pointer (`dest_info.gig_flags.is_raw and !dest_info.flags.is_const`, covering `*raw U`, `[*]raw U`, `[]raw U`, `?*raw U`), yields a raw pointer to the storage of `place` without `@constCast` and counts the variable as assigned for `V3` (`V6-G4`).
  - If any step of `&place` is not a `P1`/`P2` step (e.g. `&s.len`, `&s.ptr`, `&u.a`, `&p.f`, `&sl[i]`, or a step through a `frozen` value), `&place` stays an ordinary read-only `X2` reference (`is_const = true`), so `@ptrCast` without `@constCast` is rejected (`Sema.zig:22587`).
  - If `dest_info` is not a mutable raw pointer (e.g. safe `&U`, `[]U`, `?&U`, or `*const raw U`), `&place` is lowered as an ordinary `X2` borrow (with its loan when safe) and does **not** count as an assignment for `V3`.
- **U2. What the compiler does.**
  1. The pointer addresses the variable's own storage while the variable is in scope.
  2. `Check.zig` first verifies that `place` is not moved (`checkNotMoved`, `V6-G4d`), sets `has_raw_ops = true`, and otherwise leaves the raw cast unlinked (no `aliases`, `ptr_place`, `local_slot_root`, `binding_ptrs`, `owned_slot_ptrs`, or `origins`).
  3. Safe code loads a runtime variable from its storage at every read (`Sema` never registers `var` slots in `maybe_comptime_allocs` / `base_allocs`), and a commit stores to that storage.
- **U3. Obligations of the `unsafe` author.** Unchecked, as for every raw pointer: (1) dereference only while the variable is in scope; (2) do not write while any safe `&T`/`[]T` into the variable may still be read (`G1`); (3) leave a valid value of the variable's type; (4) do not overwrite, duplicate, or resurrect an owned value; (5) keep any reference written through the raw pointer valid for as long as the variable holds it; (6) if sent to a task via further `unsafe`, prove race freedom (`G6`).

## 6. Loops

- **L1.** Both `.loop` (`Check.zig:3575`) and `.loop_switch_br` (`Check.zig:3456`) iterate on the join of loop-entry state and all back-edge states until `mergeChanged` reports no change.
- **L2.** An iteration cap ends in a compile error, never silent continuation.
- **L3.** In-pass `gig_drop` handling updates path state (`places`, `dropped`, `parted`, `drops_run`), checks `checkNoLiveBorrow`, and records the joined `PlaceState` per `gig_drop` instruction; AIR erasure (`Check.zig:2621`), conditional rewrite, and flag allocation run once after `checkBody` converges.
- **L4.** Active `scope` and `region` stacks at `repeat` / `switch_dispatch` must match loop entry.

## 7. Owned variables

- **O1.** On `x = e` for an owned variable, after `e` finishes evaluating, whatever `x` still owns is destroyed (`moved` $\to$ no-op; `initialized` $\to$ destructor or `must_consume` error; `maybe_moved` $\to$ conditional destructor under drop flag or `must_consume` error), then the new value is stored.
- **O2. A place becomes new.** Two checker events make a place new: executing the root instruction of a place (`Check.zig:2309–2310`), and a re-initializing store to a slot (`Check.zig:2492–2498`, covering `continue :sw` dispatch stores today and `var` commits in stage A, **including** interned constant values where `val_ref.toIndex() == null`, `V6-G5b`). Each event has three consequences:
  1. **State:** `placeRedefined(state, dst)` and `state.places.put(dst, .initialized)` run unconditionally (even for `null` or `.done`).
  2. **Flags:** Drop flags of the place and of every place inside it are cleared at that root instruction or store (wrapping non-`.arg` instructions in an `Air.Block` in `Lower.zig` so `body_len` is preserved), and at the head of `setupSelfTailLoop` (`Lower.zig:775–864`) for parameters.
  3. **Names:** At commits, `X3c` ensures no second name of an overlapping place remains live.
- **O3.** Because `O1`'s destructor runs after step 2 built the new value, the new value cannot borrow from the old (`checkNoLiveBorrow` on drop and `X3b`).
- **O4.** Partial field moves `move x.f` remain allowed for structs without custom `deinit`; in stage A only a whole-variable assignment restores completeness, and commits to plain parts check that `x` itself is not moved.
- **O5.** `tail return` rejects `maybe_moved` drop markers (`extra.in_tail != 0`) just as it rejects `initialized` ones (`Check.zig:2623–2654`).
- **O6.** Compound assignments apply only to numeric and vector types (plain data).

## 8. Concurrency

- **C1 (stage A).** At `gig_spawn`, no argument's `originOf` may carry a loan on a `var` slot. Tasks borrow only constants, parameters, and `frozen` values, as today.
- **C2 (stage B).** `C1` is lifted; `scope_spawns` (`Check.zig:742–748, 1132–1136`) keeps `spawn` arguments live until `gig_scope_end` (registered before body `defer`s), so `X3a` and `X3c` (with `V6-G1` fixed) reject any assignment to a borrowed or second-named variable inside the scope after `spawn`.
- **C3.** Tasks still cannot borrow locals declared inside the `scope` (`Check.zig:2787`), task handles cannot escape to outer variables (`X5`), and raw pointers cannot be passed to `spawn` in safe code (`Sema.zig:37134`).

## 9. Relation to proposal 1

Unchanged from v6: `F3`, `F4`, and `F5` (Stages 2a/2b of Proposal 1) are dropped in favor of `var`; `F1`, `F2`, `F6–F10`, `F11` (with `W5` wiping the step-2 temporary after commit), and Stage 0 item 1 are kept.

## 10. Not included, and closed decisions

All items in Section 10 of v6 carry over unchanged, including closed decisions **`D1`** (`P3` uses `gigRequireSafeContainerInit` always plus `with`'s `containsRawPtr` check when stepping through an owned struct) and **`D2`** (`@ptrCast(&place)` in `unsafe` code per `U1–U3`, tightened by `V6-G3` and `V6-G4`).

## 11. Implementation

### Stage A0: groundwork (no new syntax)

1. **`lib/std` `unsafe_init` markers** (`R-G1`, `V4-G4`). Add `pub const unsafe_init = true;` to `std.fs.Dir.Iterator`, `std.fs.File`, `std.fs.Dir`, and `std.process.Child`, wrapping internal `lib/std` literals in `unsafe`.
2. **Pointer-cast and raw-memory `unsafe` gates** (`V6-G3`, `V6-G4b`).
   - In `Sema.girPtrCastNoDest` (`Sema.zig:22879`), call `try sema.requireUnsafe(block, src, ...)` and reject `flags.const_cast` when `!ptr_info.gig_flags.is_raw` (so non-raw mutable pointers cannot be manufactured).
   - In `Sema.girMemcpy` (`Sema.zig:25105`) and `Sema.girMemset` (`Sema.zig:25368`), call `try sema.requireUnsafe` whenever `dest_ty.isRawPtr(zcu)` or `src_ty.isRawPtr(zcu)`.
   - In `Check.zig:3010–3012`, tighten `is_make_ptr_const` to require `res_ty.isConstPtr(zcu) and !res_ty.isRawPtr(zcu)`.
3. **Canonical `placeOf` everywhere & `I1`** (`V4-G1`, `V6-G2`). Have `placeOf` (`Check.zig:1557–1560`) check `ptr_place` both before and after `resolveRoot`. Use `c.placeOf(state, ...)` instead of `state.resolveRoot(...)` at `Check.zig:2426` (`is_const_spill`), `2521/2526` (`.load`), `3005` (all value and pointer tags in `2984–3053`, linking `.optional_payload_ptr*` and `.unwrap_errunion_payload_ptr*` to `aliases` as well), and `3384` (`.try_ptr*`, plus `pointee_origins` propagation). Assert `I1` in `consumeIfAffine` (`Check.zig:1785`): `state.places.contains(root) or c.place_parent.contains(root)`.
4. **Loop fixed point (`L1`, `L2`, `L4`)**. Iterate `.loop` (`Check.zig:3575`) and `.loop_switch_br` (`3456`) until `mergeChanged` is false (failing closed on an iteration cap), and verify `active_regions` at `repeat`.
5. **Two-phase `gig_drop` & `tail return` (`L3`, `O5`)**. Keep `PathState` updates and `checkNoLiveBorrow` in `checkBody`; move `eraseMarker`, conditional rewrite, and flag allocation after convergence; reject `extra.in_tail != 0` on `.maybe_moved` as well as `.initialized`.
6. **New-place re-initialization & flag resets (`O2`, `N2`, `V4-G2`, `V6-G5b`)**. At `Check.zig:2492`, remove `if (val_ref.toIndex() != null)` so interned constants (`continue :sw .done`) re-initialize slots too. Record every new-place event (`2309` root instructions and `2492` stores) and emit `flag = false` resets in `Lower.zig` (wrapping non-`.arg` instructions in an `Air.Block` so `rewriteBody` preserves `body_len`, and resetting parameter flags at the head of `setupSelfTailLoop`).
7. **Block retention under `-fstrip` (`X5`, `N3`, `V4-G5a`)**. Move `if (block.need_debug_scope) |ptr| ptr.* = true;` above the `strip` return in `Sema.addDbgVar` (`Sema.zig:6005, 6028`), and in `Sema.inlineCall` (`7509–7514, 7612`) pass `!block.isComptime() and !block.is_typeof` to `resolveAnalyzedBlock` while choosing `.dbg_inline_block` vs `.block` from `!strip`.

### Stage A: the language

1. **Tokenizer & parser.** Restore `keyword_var`, `=` / `op=` tokens and AST tags, and `while` continue clauses; reject global/parameter/field/capture `var`; restrict assignment LHS to `Place` (`P1`, `P2`).
2. **AstGen.**
   - Dedicated commit result-location request returning the raw slot; `.ref` / `.ref_const` / `.ref_coerced_ty` on a `var` emit a `gir_var_borrow` instruction (`X2`, never `make_ptr_const`).
   - Unified `A1` lowering across `assign`, `assignOp`, shift-assign, and destructuring (`rhs` never receives the slot as result pointer; `O1` `gig_drop` before commit and `W5` temporary `gig_drop` after commit when needed).
   - Post-init marker per `var`, and scope-exit `gig_drop` reading through the slot.
   - Raw door (`U1`, `V6-G4c`): in `ptrCast` (`AstGen.zig:9238`), **only when `flags.ptr_cast` is true** and the peeled operand is `&place` with a `var` at its root, emit a `U1` GIR instruction carrying `result_type` and the syntactic steps of `place` (do not mark `V3` in `AstGen`).
3. **Sema.**
   - Record runtime `var` slots in `girAllocMut` (`3938`), `girAllocInferred(false)` (`3964` / `4082`), **and `girAllocExtended` (`3382`, `!small.is_const`, `V6-G5a`)**; track whether each recorded `var` slot receives a commit or a `U1` mutable-raw cast and report `V3` at function end (`V6-G4c`).
   - Lower `gir_var_borrow` to `.ptr_cast` (`&T`) without constant-folding.
   - Enforce `P2`, `P3` (`gigRequireSafeContainerInit` + shared `with` `containsRawPtr` helper on owned structs), and `P4` on commits, recording `(store_inst -> P5 place)`.
   - Resolve `U1` (`V6-G4a–c`): check `dest_info = dest_ty.ptrInfo(zcu)`. When `dest_info.gig_flags.is_raw and !dest_info.flags.is_const` **and** every step of `place` satisfies `P2`, project from the mutable slot, mark the `var` as mutated for `V3`, and record the cast's emitted `.ptr_cast` (including `coerced_ptr` at `Sema.zig:22853` when `dest_ty` is `[]raw U`) in `sema.gig_raw_doors`; otherwise lower `&place` through `X2` so safe casts keep loans and non-`P2` raw casts require `@constCast`.
4. **Checker.**
   - Register every `var` `.alloc` slot as a tracked place (`X1`), and add `inst_ty.isAffine(zcu)` to `collectHoldersAndScopes` (`Check.zig:726`).
   - Route `gir_var_borrow`'s `.ptr_cast` through the binding-pointer path (`Check.zig:3010–3047`) while skipping `binding_ptrs` (`X2`).
   - On `sema.gig_raw_doors` (`U2`, `V6-G4d`): run `checkNotMoved(state, op_ref)` (`Check.zig:3002`), set `c.has_raw_ops = true`, and skip all link/loan/origin tables.
   - At a recorded commit to `P` (root slot `S`): check `X3a` on `P`, `X3b` on `val_origin`, `X3c` (`V6-G1`: walk instructions whose `placeOf` overlaps `P`, skip only `S` and `c.localSlotRoot(inst) == S and !c.binding_ptrs.contains(inst)`, and reject if `isLiveAfterNormal` or `isLiveAfterDrop` is true), `O4` (`checkNotMovedProjection` on `S` for partial writes), and `O2` (`placeRedefined` + `places.put(S, .initialized)` + flag clear record). Assert no post-init store to `S` is unrecorded. Enforce `C1` at `gig_spawn`.
5. **Lowering.** Uses `Stage A0.6`'s new-place flag table unchanged.

### Stage B: relaxations

`C2` (`spawn` borrowing outer `var`s); owned fields and array elements; payload steps; origin replacement on whole-variable assignment; ending second names on assignment.

## 12. Assumed, not verified

Nothing in this document was compiled or run. Code reading resolved several earlier questions; what still rests on untested assumptions is listed below:

1. **Completeness of plain-data loan propagation (`X2`).** Reading `Type.containsBorrow` (`Type.zig:358–417`) and `Check.zig` found no remaining plain-data hole once `girAllocExtended` (`V6-G5a`) and `girPtrCastNoDest`/`girMemcpy`/`girMemset` (`V6-G3`) are included, but unlike `I1` for moves, no runtime/compiler assertion can catch a forgotten loan—an adversarial test suite in Stage A is mandatory.
2. **Runtime reproduction of Stage A0 bugs and non-regression of the existing suite.** Every Stage A0 defect (`V4-G1`, `V6-G2`, `V6-G3`, `N2` + dispatch store, `N3` + `V4-G5a`) and the claim that `L1`/`L3`/`L4`/`O5` break no existing test were established by reading `src/`, `lib/`, and `test/`, not by running the compiler.
3. **Compile-time cost of `X3c` liveness.** Adding `inst_ty.isAffine(zcu)` to `collectHoldersAndScopes` (`Check.zig:726`) widens the liveness bitsets (`words_per_set`) in functions with many owned temporaries; compile-time impact on `lib/std` must be measured.
4. **Backend reload after `U1` raw writes (`U2.3`).** Reading `Sema.zig:3433, 3462, 3961, 3991` confirms `Sema` never constant-folds runtime `var` slots; that LLVM, C, and native backends never forward a prior store past a call or store using an escaped `@ptrCast(&place)` pointer must be tested under `-OReleaseFast`.

## 13. Tests that each stage owes

Every program in the right column runs on the LLVM backend and `-ofmt=c`, stripped and unstripped.

| Stage | Must be rejected | Must run correctly |
|---|---|---|
| A0 | 17-variable borrow rotation escaping a `region` in `while` and `continue :sw`; safe literals of `File`, `Dir`, `Dir.Iterator`, `Child`; stripped `blk: { const inner: u32 = f(); break :blk &inner; }` and `inline fn` returning `&inner`; `(@constCast(&c)).* = 1`, `@memset(@constCast(&c), 0)`, and safe `@memset(raw_ptr, 0)` / `@memcpy(raw_ptr, src)` (`V6-G3`); use after `opt.?.deinit()`, `(try eu).deinit()` twice, `if (opt) \|*p\| consume(move p.*)` + use of `opt`, and the `.agg_field_val` forms `if (s.opt) \|v\| consume(move v)` and `s.buf.append(1)` after `&s.field` (`V6-G2`); conditionally moved local before `tail return` | existing test suite; `N2` loop, `V4-G2` branch-projected field in loop, self-tail parameter flag reset, and `continue :sw` (both `second()` and interned `.done` with `else => \|u\|`, `V6-G5b`) each run every destructor once; `const b2 = try opt.?.append(1)` and `return s.buf.append(1)` after `&s.buf` destroy once |
| A, declarations & places | container/param/field/capture `var`; uninitialized `var`; safe `= undefined`; never-assigned `var` (including `var x = 1; _ = unsafe @alignCast(&x);` and `const r: &U = unsafe @ptrCast(&x);`, `V6-G4c`); shadowing; nested-container capture; `s.len = n`; `p.* = v`; `sl[i] = v`; `u.a = v`; `opt.? = v`; `f.handle = 0`; `unsafe_init` field; external raw-pointer field; external field write on owned struct containing raw pointer at depth (`r.head = n`, `conn.bytes_sent += n`); `frozen` step; owned field write | typed, inferred, and **`align(16)`** `var` (`V6-G5a`); `comptime var`; mixed destructuring; `errdefer` rollback; `state.grid[r][c] ^= m`; same-file `conn.bytes_sent += n`; external plain struct holding `Allocator`; whole `frozen` replacement; all `with` verdicts unchanged |
| A, order & uses by name | field read, borrow, or method call on moved `var`; move through external `&T`; the first five programs of v6 section 5 (and the same on **`var x align(16)`**); pointer capture + array write; `outer = &inner` (`var`, `const`, `inline fn`, stripped and unstripped) | `a, b = .{ b, a }`; `x, y = .{ move y, move x }`; `const q = &p; p = .{ .x = q.y, .y = q.x };` straight and in loop (`review3`, 2.3); failing `try` leaves `var` and ownership intact; `x += blk: { x = 5; break :blk 1; }`; `inspect(&x); x += 1;`; `x = next(&x)`; `pair.b += 1` under live `&pair.a`; `opt = try opt.?.append(b)`; `eu = try (try eu).append(b)` |
| A, second names (`X3c`) | `const b = x; x = e; use(&b);` (on both destructor-bearing `unique Buf` and destructorless `unique Token`, `V6-G1`); **`const r: &unique Buf = &(@as(unique Buf, x)); x = Buf.init(a); use(r.asSlice());`** (`V6-G1`); `const b = x; x = e;`; `const b = x; consume(move b); x = e;`; `if (opt) \|v\| { opt = null; consume(move v); }`; **`inspect(&s.opt); if (s.opt) \|v\| { s = fresh; consume(move v); }`** (`V6-G2`); `switch` owned capture + assign; `consume2(s.a, blk: { s = fresh(); break :blk 1; })`; `defer` using second name + assign | `if (opt) \|v\| { use(&v); } opt = null;`; `const old = move opt; opt = null; if (old) \|v\| consume(move v);`; `while (c) { const b = x; inspect(&b); x = next(move b); }`; `switch (move state)` re-initializing every prong; each destructor runs once |
| A, owned, concurrency & `unsafe` | `must_consume` overwrite; un-reinitialized loop move; `tail return` with `initialized` or `maybe_moved` `var`; `spawn f(&x)` (direct, `align(16)`, through `const`, struct, helper `&outer`, or `&b` / `&(@as(unique T, x))`); `@ptrCast(&x)` outside `unsafe`; `const p: *raw T = &x;`; `@ptrCast(&c)` on `const c`; **`@ptrCast(&s.len)`, `@ptrCast(&u.a)`, `@ptrCast(&frozen_var.x)` without `@constCast`** (`V6-G4a`); **`consume(move s.f); _ = @ptrCast(&s.f)` to `*raw Buf`** (`V6-G4d`); `const r: &U = @ptrCast(&x);` or `const r: []U = @ptrCast(&x);` used after `x = e` (`V6-G4b`) | `buf = try buf.append(x)` in loop; `if (c) close(move opt); opt = null;`; `wipe_on_drop` wipes step-2 temp; tasks borrowing `const` built with `var`; `var words: [80]u32` filled via `[*]raw u32` and `[]raw u8` `@ptrCast(&words)` under `-OReleaseFast`; `@ptrCast(&s.buf[4])` satisfies `V3` |
| B, C2 | assignment after `spawn` before `scope` exit (direct, helper `&outer`, second name `&b`, and rvalue spill `&(@as(unique Buf, x))`, including from `defer` inside `scope`) | assignment before `scope` and after `scope` |
