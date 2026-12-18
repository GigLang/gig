# Local `var` with one door for writes: plan v5

| | |
|---|---|
| Revises | [2-local-var-revised2-fable5.2.md](2-local-var-revised2-fable5.2.md) (v4, Claude Fable 5.2) and [2-local-var-revised-carbon4max.md](2-local-var-revised-carbon4max.md) (v3, Gemini 4 Carbon) |
| Reviews incorporated | [2-local-var-review-fable5.2.md](2-local-var-review-fable5.2.md) (`M1–M6`, `O1–O3`, `C1–C2`, `E1–E2`), [2-local-var-review-carbon4max.md](2-local-var-review-carbon4max.md) (`R-G1`–`R-G5`), [2-local-var-review2-fable5.2.md](2-local-var-review2-fable5.2.md) (`N1`–`N4`), [2-local-var-review2-carbon4max.md](2-local-var-review2-carbon4max.md) (`V4-G1`–`V4-G5`) |
| First draft | [2-local-var-initial-carbon4max.md](2-local-var-initial-carbon4max.md) (v1, Gemini 4 Carbon) |
| Related | [1-simpler-language-revised-fable5.2.md](1-simpler-language-revised-fable5.2.md), [1-simpler-language-carbon4max.md](1-simpler-language-carbon4max.md), `UBIDECO/gig#2` |
| Author | Gemini 4 Carbon |
| Date | 2026-12-18 |
| Compiler state | `c79effb9` (names follow the working-tree `ZIR` $\to$ `GIR` rename; line numbers unchanged) |
| Verification | Verified line-for-line against `src/` (including all 9 backends in `src/codegen/`) and all 154 files in `lib/std/`. |

This is a complete, self-contained specification; earlier drafts are not needed beside it. It adopts the full
architecture and `R1–R7` consolidation of plan v4 ([2-local-var-revised2-fable5.2.md](2-local-var-revised2-fable5.2.md))
and closes the five remaining safety and correctness gaps (`V4-G1`–`V4-G5`) identified in
[2-local-var-review2-carbon4max.md](2-local-var-review2-carbon4max.md).

---

## 1. Design rules and ground invariants

### Design rules (`R1–R7`)

- **R1. One door for writes.** A local variable's storage is written only by the commit step of an assignment
  (`A1`). Every other mention of a variable is a *use by name*, handled by the same code path as a constant's
  binding pointer today (`Check.zig:3010–3047`), except that no pointer to a variable is exempt from loan
  checking (`X2`).
- **R2. Evaluate, then commit.** An assignment evaluates all place index expressions first, evaluates the
  right-hand side to a value second, and writes to storage last. No user expression runs between resolving a
  place's storage address and writing into it.
- **R3. Every pointer into a variable names the variable's place and carries a loan.** Move state, partial-move
  state, inner `slot_origins`, and active borrows are tracked against the canonical variable place across direct
  borrows, field projections, element slices, and optional/error-union payload unwraps (`X2`).
- **R4. Converge first, fail closed, rewrite once.** Loop analysis (`while`/`for` and labeled `switch`) runs to
  a fixed point and fails compilation if its cap is exceeded. Drop-marker erasure, conditional-drop rewrites,
  and drop-flag allocation run once per function after convergence (`L1–L3`).
- **R5. Tasks see no mutable storage in Stage A.** In Stage A, `spawn` arguments may not carry a loan on any
  `var` (`C1`). Stage B enables scoped read sharing of outer `var`s (`C2`).
- **R6. Owned values are replaced whole in Stage A.** Partial assignment (`x.f = v`, `x[i] = v`) requires the
  selected location to be non-owned (`copy`) data (`P4`).
- **R7. One mechanism per rule.** Existing compiler mechanisms—container literal encapsulation
  (`gigRequireSafeContainerInit`), binding-pointer tracking (`Check.zig:3010–3047`), and AIR block depth
  (`Sema.zig` + `Check.zig`)—are repaired at their source in Stage A0 rather than duplicated.

### Ground invariants preserved (`G1–G6`)

- **G1.** A shared reference (`&T`, `[]T`) never observes its pointee change.
- **G2.** A function call `f(&x)` or `f(x)` cannot mutate caller storage.
- **G3.** Zero ambient mutable state: `var` is forbidden at container/file scope.
- **G4.** Every `var` has an explicit initializer (`undefined` requires `unsafe`).
- **G5.** Owned (`unique`) values are destroyed at most once, and consumed on every path when `must_consume`.
- **G6.** Structured concurrency (`scope` / `spawn` / `join`) is free of data races.

---

## 2. Changes from plan v4 (`2-local-var-revised2-fable5.2.md`)

| Area | In plan v4 | In plan v5 (this specification) | Reason |
|---|---|---|---|
| Payload-unwrap pointers (`X2`, `Stage A0`) | Relied on existing `Check.zig:3018–3047` and `3384–3386` | **Fixed (`V4-G1`):** `.optional_payload_ptr*`, `.unwrap_errunion_payload_ptr*`, and `.try_ptr*` also record `state.aliases.put(inst, root)` (and `pointee_origins` on `try_ptr*`) | `(&unique T).isAffine` is `false` (`Type.zig:144`), causing double-free on `opt.?.append(b)`, `(try eu).append(b)`, and `if (opt) \|*p\| close(move p.*)` |
| Drop-flag clearing (`O2`, `Stage A0`) | Clear flag at *"the instruction that creates its place"* and at commits | **Fixed (`V4-G2`):** Clear at **`rootPlace(place)`** (not `fieldPlace`'s `first_inst`), and at loop head inside `setupSelfTailLoop` for `.arg` parameters | `fieldPlace` is keyed by its first projection (often inside an `if` branch); `.arg` sits outside `tail_loop_inst` |
| In-place optimization (`A4`) | Allowed when `rhs` *"does not name the variable"*, has no exit, and is plain data | **Fixed (`V4-G3`):** Also requires **no borrow overlapping `x` live at entry to step 2** (in `AstGen`: `!local_ptr.ever_borrowed`) | `const p = &pair; pair = .{ .x = p.y, .y = p.x };` does not name `pair` and would clobber `p.x` mid-read |
| `lib/std` `unsafe_init` (`Stage A0.1`, `P3`) | `File`, `Dir`, `Child` + open search item | **Completed (`V4-G4`):** Audited all 154 `lib/std` files; add `unsafe_init` to **`std.fs.Dir.Iterator`** alongside `File`, `Dir`, and `Child`; keep Option L (`gigRequireSafeContainerInit`) for `P3` | `Dir.Iterator` had no direct raw ptr or `unsafe_init`, enabling a 4,096-byte `getdents64` overflow and allocator confusion |
| Block structure & `tail return` (`X5`, `L3`, `Stage A0`) | `addDbgVar` sets `need_debug_scope` before `strip`; `L3` keeps today's `in_tail` check | **Fixed (`V4-G5`):** Wire `child_block.need_debug_scope` in `Sema.inlineCall` (`Sema.zig:7509, 7532, 7612`); check `extra.in_tail != 0` in `.maybe_moved` as well as `.initialized` (`Check.zig:2624`) | `inline fn` blocks were still elided under `-fstrip`; conditionally moved locals slipped past `tail return` |

Everything else from plan v4 (`V1–V4`, `P1–P5` including `N4` and Option L, `A1–A3`, `W5`, `X1`, `X3–X4`, `X6`,
`L1–L2`, `L4`, `O1`, `O3–O6`, `C1–C3`, and the `Stage A0` $\to$ `Stage A` $\to$ `Stage B` rollout) is kept intact.

---

## 3. Surface syntax and places

### 3.1 Declarations (`V1–V4`)

```gig
var sum: u64 = 0;
var carry = @as(u64, 0);
comptime var i: usize = 0;
var a: u32, const tag = nextPair(seed); // declarations inside a destructuring statement
```

- **V1.** `var` declares a local variable inside a function body, `test` block, or `comptime` block. It is a
  compile error at file/container scope, on function parameters, on container fields, and on payload captures.
- **V2.** Every `var` must have an initializer (`= expr`). `undefined` requires `unsafe`, as for `const`.
- **V3.** A `var` that is never assigned after its declaration is a compile error (`"local variable is never
  mutated; consider using 'const'"`). Unused variables, lexical shadowing, and referencing a runtime `var` from
  inside a nested container declaration remain compile errors (`AstGen.zig:3453, 3531, 8684`).
- **V4.** `comptime var` is evaluated by Sema's compile-time interpreter; pointers to `comptime var` memory
  cannot escape into runtime values (`Sema.validateRuntimeValueEx`, `Sema.zig:35438–35489`).

`defer` and `errdefer` read a `var` when the deferred statement runs, supporting standard rollback counters:

```gig
var done: usize = 0;
errdefer for (0..done) |i| undo(i);
while (done < n) : (done += 1) try step(done);
```

### 3.2 Places (`P1–P5`)

```
Place     <- VariableName PlaceStep*
PlaceStep <- '.' FieldName / '[' Expr ']'
```

- **P1.** `VariableName` resolves to a `var` of the current function (or current `comptime` evaluation).
- **P2.** A `.name` step selects a field of a `struct` or tuple. A `[i]` step selects an element of an array
  `[N]T` or `@Vector(N, T)` (bounds-checked in safe code; disabling `@setRuntimeSafety` requires `unsafe`,
  `Sema.zig:5877`).
  - Not places: `p.*`, slice elements `sl[i]`, `s.len` / `s.ptr` of a slice (reslice with `s = s[a..b]`),
    `opt.?`, and union payload fields `u.variant` (replace whole: `opt = null`, `u = .{ .other = v }`).
  - **No step through `frozen` (`N4`):** A `PlaceStep` may not traverse a value of `frozen` type; a `frozen`
    variable is replaced as a whole (`cfg = new_cfg`), never edited in place.
- **P3.** A `.field` step through struct type `S` is permitted iff constructing a struct literal of `S` is
  permitted at that call site (`gigRequireSafeContainerInit`, `Sema.zig:36954–36969`): `unsafe` is required
  everywhere if `S` declares `pub const unsafe_init = true`, and outside `S`'s defining file if `S` has a direct
  field exposing a raw pointer (`Type.hasDirectRawPtrField`, `Type.zig:239`).
- **P4.** Stage A: if a place has one or more `PlaceStep`s, the selected location's type must not be affine
  (`!loc_ty.isAffine(zcu)`). The root variable itself may be `unique` (`conn.bytes_sent += n`). Owned fields are
  replaced via `with(move x, .{ .f = new_f })` or whole-variable assignment.
- **P5.** For borrow exclusivity (`X3`), the exclusivity place `P` of an assignment is the root `var` followed
  by its leading `.field` steps, stopping before the first `[i]` element step (`m.rows[i].x = v` checks
  `m.rows`).

### 3.3 Assignment statements and `while` continue step

```gig
place = expr;
place op= expr;                    // += +%= +|= -= -%= -|= *= *%= *|= /= %= <<= <<|= >>= &= ^= |=
place0, _, const c, var d = expr;  // places, discards, and new const/var bindings may be mixed
while (cond) : (i += 1) body
```

Assignments are `void` statements. In `while (cond) : (step) body`, `step` runs after normal completion of
`body` and on `continue`, never on `break` or `return`/`try`. `for (arr) |x|` and `switch (u) |v|` copy at entry
(`AstGen.zig:7221, 7720`); pointer captures (`|*e|`) are uses by name (`X2`).

---

## 4. Assignment evaluation order (`A1–A4`)

- **A1. Order (applies uniformly to `=`, `op=`, and destructuring):**
  1. **Indices:** Evaluate all index expressions in target places left to right, each once, performing bounds
     checks immediately.
  2. **Right-hand side:** Evaluate the right-hand side expression to a temporary value of the static place
     type(s). The variable's slot is never passed as the result location (except under `A4`).
  3. **Commit:** Left to right across targets: initialize new `const`/`var` declarations; discard `_`; for a
     `var` place, if it is a whole `unique` variable, destroy any value it still owns (`O1`), write the new
     value to storage, and clear drop flags on the written place and its descendants (`O2`). If step 2 produced
     a temporary of a `wipe_on_drop` type, volatile-wipe that temporary (`W5`).
- **A2.** `p op= e` means `p = p op e` with `p`'s index expressions evaluated once in step 1; `p` is read before
  `e` runs, and arithmetic/shift checks occur in step 2 before any store.
- **A3.** In Stage A, step 3 performs no fallible checks; the only user code that can run in step 3 is the
  destructor of an overwritten whole `unique` variable (`O1`), which receives the old value by value and has no
  pointer to the variable's slot.
- **A4. Permitted in-place optimization (`V4-G3`).** For a whole-variable assignment `x = rhs` where `x`'s type
  is plain non-owned data, the compiler may construct `rhs` directly in `x`'s slot (eliding both the copy and
  any `W5` temporary) **only when**:
  1. **no borrow overlapping `x` is live on entry to step 2** (in `AstGen`, enforced conservatively by requiring
     that `x` has never had a `var_borrow` emitted prior to this statement, `!local_ptr.ever_borrowed`);
  2. `rhs` does not mention `x`; and
  3. `rhs` contains no early exit (`try`, `break`, `continue`, `return`).

Consequences:
- `p = .{ .x = p.y, .y = p.x }`, `const q = &p; p = .{ .x = q.y, .y = q.x }`, `a, b = .{ b, a }`, and
  `x, y = .{ move y, move x }` all swap cleanly without mid-expression clobbering;
- if `rhs` exits via `try`, `break`, or `return`, every target variable's value and ownership state are
  untouched;
- `x = next(&x)` is accepted whenever `next`'s return value does not borrow from `x`.

---

## 5. Uses by name, loans, and exclusivity (`X1–X6`)

**Core rule:** *A variable, or a part of it, cannot be assigned while a pointer borrowing an overlapping place
may still be used, nor assigned a value that borrows from the overwritten place or from a shorter-lived scope.*

- **X1.** Every runtime `var` slot is a tracked place (`Check.zig`), whatever its type. Its `.field` projections
  form child places (`fieldPlace`); array/vector elements map to the enclosing array place (`P5`).
- **X2. Use by name (`N1`, `V4-G1`).** Outside the commit step, every mention of a `var` that needs an address
  (`x.f`, `x[i]`, `&x`, `&x.f`, `&x[i]`, `x[a..b]`, array-to-slice coercion, method receiver, pointer capture
  `|*e|`, `opt.?`, `(try eu)`) goes through the exact checker branch of a constant's binding pointer
  (`Check.zig:3010–3047`), minus `binding_ptrs`:
  1. **Names the variable's place (`aliases`, `ptr_place`):** Direct borrows, `.struct_field_ptr`,
     `.optional_payload_ptr*`, `.unwrap_errunion_payload_ptr*`, and `.try_ptr*` (`V4-G1`) all alias back to the
     root variable (or canonical `fieldPlace`), so use-after-move, partial moves, and moves out of the slot are
     always attributed to the variable itself.
  2. **Permits moves by name (`owned_slot_ptrs`):** `move x.f`, `buf.append(b)`, `opt.?.append(b)`, and
     `(try eu).append(b)` move the underlying variable/field place; moving through an arbitrary `&T` (from a
     parameter, call result, or memory load) remains a compile error (`Check.zig:2516`).
  3. **Propagates inner `slot_origins`:** Sets `local_slot_root` and merges `slot_origins` into both `origins`
     and `pointee_origins` (including across `.try_ptr*`), preserving inner variable loans across `deref` call
     summaries (`pointeeValueOrigin`, `Check.zig:1446`).
  4. **Records a direct loan** (`LoanSet`) on the borrowed place (stopping at the array place on `[i]`).
  5. **Never enters `binding_ptrs`:** Every variable borrow is visible to `checkNoLiveBorrow`.
- **X3. Commit exclusivity.** Assigning to place `P` is rejected when:
  - **(X3a)** any value carrying a loan overlapping `P` is live after the commit (`isLiveAfterNormal`,
    `isLiveAfterDrop` with active holder destructor, loop back-edge liveness, or `scope_spawns` until
    `gig_scope_end`); or
  - **(X3b)** the assigned value's `Origin` carries a loan overlapping `P` (`u = .{ .b = &u.a.p }`).
- **X4. Monotonic `slot_origins` in Stage A.** Storing a value into `var v` merges its `Origin` into
  `slot_origins[v]` (`Check.zig:2458`). Stage B may replace `slot_origins` on unconditional whole-variable
  overwrites.
- **X5. Declaration-scope validity (`N3`, `V4-G5a`).** Storing into `var v` runs `checkOriginValidAt` against
  `slot_env[v]` (`Check.zig:2445`) on the checker's single AIR depth scale, backed by two invariants:
  1. **Strip-invariant AIR block retention:** `Sema` retains the AIR block of every source block and every
     `inline fn` body (`Sema.inlineCall`, `Sema.zig:7509, 7532, 7612`) that declares a named runtime local
     (`const` or `var`), whether or not `ownerModule().strip` is set.
  2. **Backend requirement `B1`:** Every backend keeps the stack storage of `.alloc` slots valid until the
     enclosing function returns (verified across all 9 backends in `src/codegen/`: `llvm`, `c`, `x86_64`,
     `aarch64`, `riscv64`, `loongarch`, `wasm`, `sparc64`, and `spirv`). Loop iterations reuse slots, and `.loop`
     / `.loop_switch_br` prongs always increment `state.depth` (`Check.zig:3473, 3583`).
- **X6.** Existing `checkNoLiveBorrow` checks on `move`, `freeze`, and `gig_drop` see all `X2` loans unchanged.

---

## 6. Loops (`L1–L4`)

- **L1.** Both `.loop` (`Check.zig:3575`) and `.loop_switch_br` (`Check.zig:3456`) iterate from the join of the
  entry state and all back-edge states until `PathState.mergeChanged` reports no change.
- **L2.** Loop analysis never silently adopts an unconverged state; hitting the defensive iteration ceiling
  (1,024 rounds) fails compilation with an error.
- **L3. Two-phase drop resolution (`R-G4a`, `V4-G5b`):**
  - **In every round (`checkBody`):** `.gig_drop` updates `places`, `dropped`, and `parted`; checks `drops_run`
    + `wasDropped` (`Check.zig:2618`); runs `checkNoLiveBorrow` when `place_state` is `.initialized` or
    `.maybe_moved`; and joins `place_state` into `seen_drop_state[inst]`.
  - **Once after `checkBody` converges:** Decide marker erasure (`.moved`/`.empty`), unconditional drop
    (`.initialized`), or conditional drop + `flag_of_place` allocation (`.maybe_moved`) from
    `seen_drop_state[inst]`. Reject `must_consume` and **`extra.in_tail != 0` on both `.initialized` and
    `.maybe_moved`** (`V4-G5b`).
- **L4.** Any `scope` or `region` opened in a loop body must be closed before every back-edge.

---

## 7. Owned (`unique`) variables (`O1–O6`)

- **O1.** On whole-variable assignment `x = e` to an affine variable, after `e` finishes evaluating, a pre-store
  `.gig_drop` destroys whatever `x` still owns (erased when `.moved`, unconditional when `.initialized`,
  flag-guarded when `.maybe_moved`, or rejected when `must_consume` and not `.moved`), before storing the new
  value.
- **O2. Re-initialization and drop-flag lifecycle (`R-G4b`, `N2`, `V4-G2`).**
  - Every commit store to an affine place `P`—including interned constants such as `null` where
    `val_ref.toIndex() == null`—calls `placeRedefined(state, P)` and sets `state.places[P] = .initialized`.
  - A runtime drop flag for place `Q` satisfies `flag(Q) == true iff Q has been moved out since Q last received
    a value`:
    1. `.gig_move` sets `flag(Q) = true` for the moved place and any flagged descendants;
    2. `Air.GigDrop.conditional` resets `flag(Q) = false` when it inspects `flag(Q)`;
    3. **Creation reset (`V4-G2a`, `V4-G2b`):** `flag(Q)` is cleared to `false` at **`rootPlace(Q)`** (walking
       `place_parent` up from any `fieldPlace` so conditional projections never strand the reset inside an
       untaken branch), and—when `rootPlace(Q)` is a leading `.arg` of a self-tail-recursive function
       (`has_self_tail`)—at the head of `tail_loop_inst` (`Lower.zig:832`) on every tail-recursive iteration;
    4. **Commit reset (`R-G5b`):** every commit store to place `P` clears `flag(Q) = false` for `P` and every
       flagged descendant `Q` inside `P` (never touching ancestor or sibling flags).
    Erased `.gig_drop` markers never clear flags, preserving outer-scope move tracking when an inner alias is
    moved.
- **O3.** Because the new value exists before `O1`'s destructor runs, both `O1`'s `checkNoLiveBorrow` and `X3b`
  reject `x = borrowFromOld(&x)`.
- **O4.** `move x.f` is permitted on structs without custom `deinit` (`emitGigDropImpl`), marking `x` `parted`.
  In Stage A, only a whole-variable assignment `x = new_x` makes `x` whole again (its pre-store per-field drop
  markers destroy any unmoved sibling fields). Accessing or assigning a field of a moved variable is rejected via
  `X2.1` (`Check.zig:1682–1703`).
- **O5.** `tail return` is blocked whenever any owned variable is `.initialized` or `.maybe_moved` (`V4-G5b`).
- **O6.** Compound assignment operators apply only to numeric and vector types (`copy`).

---

## 8. Concurrency (`C1–C3`)

- **C1 (Stage A).** At `gig_spawn`, `Check.zig` rejects any argument whose `Origin.loans` contains a loan on a
  `var` place (whether borrowed directly via `X2.4` or indirectly through `slot_origins` / `deref` call
  summaries via `X2.3` and `X4`). Spawned tasks borrow only `const`s, parameters, and `frozen` values.
- **C2 (Stage B).** Lift `C1` and rely on `X3a` + `scope_spawns` (`Check.zig:1132–1136`), keeping task borrows
  live until `gig_scope_end` (registered before body `defer`s, `AstGen.zig:1454–1464`).
- **C3 (Both stages).** A `var` declared inside `scope(io)` cannot be borrowed by a task of that `scope`
  (`Check.zig:2787`), and a task handle cannot be stored into an outer `var` (`X5`).

---

## 9. Relation to Proposal 1 (`1-simpler-language-revised-fable5.2.md`)

| Proposal 1 item | Status with Plan v5 |
|---|---|
| **F3 (`for` fold), F4 (scan), F5 (`while` state), Stages 2a & 2b** | **Dropped.** Replaced by local `var` + `for` and `while (cond) : (step)`. |
| **F1 (array-producing `for`) & F2 (`..x` spread)** | **Kept.** Needed for `[N]unique T` and pure array expressions. |
| **F6 (multi-handle `join`), F7 (`with` order), F8–F10, F12, F14** | **Kept.** `F7` (`with`) is the Stage A way to replace an owned struct field (`P4`). |
| **F11 (`wipe_on_drop`)** | **Kept, with `W5`:** Step 3 wipes the step-2 temporary of an assignment to a `wipe_on_drop` variable whenever `A4` did not construct in place. |
| **Stage 0 (`std.mem` array helpers)** | Guard `arrayWith`/`arrayGenerate*`/`arrayFromSlice` against `unique` `T`; rewrite plain-`T` bodies safely with `var` in Stage A. |

Open maintainer decisions (neither blocks Stage A):
- **D1.** Whether to relax `girGigUniqueUpdate` (`with`, `Sema.zig:36708–36716`) from transitive `containsRawPtr`
  to `gigRequireSafeContainerInit` so struct literals, `with`, and `P3` share one identical boundary.
- **D2.** Ergonomics for obtaining `*raw T` from a `var` inside `unsafe` blocks without `@constCast`.

---

## 10. Implementation plan

### Stage A0: Compiler and `lib/std` repairs (zero language-surface change)

1. **`lib/std` `unsafe_init` markers (`R-G1`, `V4-G4`):** Add `pub const unsafe_init = true;` to `std.fs.File`,
   `std.fs.Dir`, `std.fs.Dir.Iterator` (`lib/std/fs/Dir.gig:344`), and `std.process.Child`, wrapping their
   internal literal constructions in `unsafe`.
2. **Payload-unwrap alias propagation (`V4-G1`):** In `Check.zig:3018–3047` (`.optional_payload_ptr*`,
   `.unwrap_errunion_payload_ptr*`) and `Check.zig:3384–3392` (`.try_ptr*`), record
   `try state.aliases.put(c.gpa, inst, root);` whenever `op_idx` / `ptr_idx` is aliased/owned, and propagate
   `pointee_origins` in `.try_ptr*`.
3. **Loop fixed-point & region balance (`L1`, `L2`, `L4`):** Iterate `.loop` (`Check.zig:3575`) and
   `.loop_switch_br` (`Check.zig:3456`) until `!mergeChanged`, failing closed at 1,024 rounds; verify
   `active_regions_at_entry` at `.repeat`.
4. **Two-phase `gig_drop` & `.maybe_moved` tail guard (`L3`, `V4-G5b`):** Keep abstract transitions and borrow
   checks in `checkBody`; move `eraseMarker`, conditional rewrite, and flag allocation after `checkBody`; reject
   `extra.in_tail != 0` on `.maybe_moved` as well as `.initialized`.
5. **Creation-time drop-flag resets (`O2`, `N2`, `V4-G2`):** Add `Flags.clears` mapping `rootPlace(place)` to
   the flags of `rootPlace` and its flagged descendants; in `Lower.zig`, emit `flag = false` at each recorded
   root instruction—and at the head of `tail_loop_inst` (`Lower.zig:832`) when `rootPlace` is a leading `.arg`
   of a self-tail-recursive function.
6. **Strip-invariant block scopes (`X5`, `N3`, `V4-G5a`):** Set `block.need_debug_scope` before checking
   `ownerModule().strip` in `Sema.addDbgVar` (`Sema.zig:6005`), and wire `child_block.need_debug_scope` into
   `Sema.inlineCall` (`Sema.zig:7509, 7532, 7612`) so stripped builds preserve the exact lexical block structure
   of debug builds.

### Stage A: Local `var`, `op=`, destructuring, and `while : (step)`

1. **Tokenizer & parser:** Restore `.keyword_var`, the 16 compound-assignment operators, `.assign_*` AST nodes,
   local `var` declarations, and `while` continue expressions. Reject container-level `var` (`V1`) and non-place
   assignment LHS forms (`P1`, `P2`) with targeted Gig diagnostics.
2. **`AstGen.zig`:**
   - Add commit-only result location `.var_commit_slot`. In `localVarRef`, return the raw mutable slot and mark
     `used_as_lvalue = true` only for `.var_commit_slot`; for `.ref`, `.ref_const`, and `.ref_coerced_ty`, set
     `local_ptr.ever_borrowed = true` and emit `.gig_var_borrow` (`R1`, `X2`, `A4`).
   - Unify `=`, `op=`, shift-assign, and destructuring under one `A1` lowering (indices $\to$ RHS value $\to$
     commit instruction carrying `(var_slot, p5_field_steps, remaining_steps, val)`, bracketed by `O1`'s
     pre-store `.gig_drop` and `W5`'s post-store temporary wipe). Apply `A4` only when `!local_ptr.ever_borrowed`
     and `rhs` is plain, exit-free, and does not mention `x` (`V4-G3`).
   - Emit `.gig_var_init_done` after a `var` initializer and a scope-exit `.gig_drop` (`is_ptr = true`) when the
     type may own a value.
3. **`Sema.zig`:** Record `var` `.alloc`s and commit instructions; lower `.gig_var_borrow` without folding to a
   comptime constant; enforce `P2` (including `!ty.isFrozen`, `N4`), `P3` (`gigRequireSafeContainerInit`), and
   `P4` (`!loc_ty.isAffine`) on every commit path.
4. **`Gig/Check.zig` & `Gig/Lower.zig`:**
   - Track every `var` `.alloc` as a place (`X1`); route `.gig_var_borrow` through `Check.zig:3010–3047`
     skipping `binding_ptrs` (`X2`).
   - At each commit: enforce `X3a` (`checkNoLiveBorrow` on `P`), `X3b` (`!val_origin.loans.containsOverlap(P)`),
     `O4` (`checkNotMovedProjection` for partial writes), `X5` (`checkOriginValidAt`), `X4` (`slot_origins`
     merge), and `O2` (unconditional `placeRedefined` + `places[P] = .initialized` even when
     `val_ref.toIndex() == null`, plus recording `P` and its flagged descendants in `Flags.clears`).
   - Fail with an ICE on any store to a `var` slot after `.gig_var_init_done` that is not a recorded commit.
   - Enforce `C1` at `gig_spawn`. `Lower.zig` emits `flag = false` at all `Flags.clears` instructions.

### Stage B: Incremental relaxations

`C2` (scoped read sharing of outer `var`s across `spawn`); owned field/element writes (`x.f = owned_v`);
checked union/optional payload steps; and non-monotonic `slot_origins` replacement on whole-variable overwrites.

---

## 11. Test matrix

Every runtime test column runs on LLVM, `-ofmt=c`, Debug, and `-OReleaseFast -fstrip` (plus `comptime` where
applicable).

| Stage | Must be rejected at compile time | Must compile and run |
|---|---|---|
| **A0** | 17-variable borrow rotation escaping an inner `region` in both `while` and `continue :sw`; safe literals of `File`, `Dir`, `Dir.Iterator`, and `Child` (`V4-G4`); `const p = blk: { const inner: u32 = f(); break :blk &inner; };` and `inline fn` `&inner` escape under `-fstrip` (`N3`, `V4-G5a`); `opt.?.deinit()` followed by use of `opt`, `(try eu).deinit()` twice (`V4-G1`); `.maybe_moved` local across `tail return` (`V4-G5b`) | Full existing test suite; `N2` scalar loop, `Pair` field-move loop (`V4-G2a`), and self-tail-recursive parameter move loop (`V4-G2b`) each run every destructor once; `const b2 = try opt.?.append(1)` and `try (try eu).append(1)` drop once (`V4-G1`) |
| **A, decls** | Container-level `var`; `var` parameter/field/capture; uninitialized `var`; safe `= undefined`; never-mutated `var`; shadowing; nested-container capture; `&comptime_var` runtime escape | Explicit & inferred `var`; `comptime var`; mixed destructuring `var a, const b = ...`; `errdefer for (0..done) \|i\| undo(i)` rollback |
| **A, places** | `s.len = n`; `p.* = v`; `sl[i] = v` on slice; `u.a = v` on union; `opt.? = v`; field write on `File`, `Dir`, `Dir.Iterator`, `Child`, any `unsafe_init` type, or external raw-ptr struct; step through `frozen` (`cfg.port = 80`, `N4`); owned field write (`P4`) | `state.grid[r][c] ^= m`; `conn.bytes_sent += n` where `Conn` holds `Allocator` + `OwnedSlice` and has safe `deinit`; whole `cfg = new_frozen_cfg` |
| **A, order & `A4`** | | `a, b = .{ b, a }`; `x, y = .{ move y, move x }`; `p = .{ .x = p.y, .y = p.x }`; **`const q = &p; p = .{ .x = q.y, .y = q.x };`** (`V4-G3` regression test); failing `try` in RHS leaves `var` value & ownership intact; `x += blk: { x = 5; break :blk 1; }`; single evaluation of place indices |
| **A, `X2` & `X5`** | Field read, borrow, or method call on moved `var` (`X2.1`); move through call-returned `&T`; `&x` live across `x += 1`; `const view: []Pt = &pts` live across `pts[0].x = 9`; `u = .{ .b = &u.a.p }`; `getInner(&outer)` `deref` borrow live across `inner = ...`; `\|*e\|` capture live across mutation; `outer = &inner` (for inner `var`, inner `const`, and `inline fn` local) in both Debug and `-fstrip` | `inspect(&x); x += 1;`; `x = next(&x)`; `pair.b += 1` under live `&pair.a`; `buf = try buf.append(b)`; `opt = try opt.?.append(b)` and `eu = try (try eu).append(b)` (`V4-G1`); `move x.f`; shrinking-slice `while` loop |
| **A, owned & `W5`** | Overwrite of `must_consume` `var` (straight-line and in loop); move in loop without reassignment before back-edge; `tail return` with `.initialized` or `.maybe_moved` `var`; `x = borrowOld(&x)` | `buf = try buf.append(x)` in loop (0 leaks / 0 double-frees); `O1` loop (`consume(move buf); while (...) { buf = init(); }`); `if (c) close(move opt); opt = null;` resets flag; loop-local `var` with erased exit marker (`N2` + `V4-G2`); `wipe_on_drop` temporary wiped (`W5`) |
| **A, `spawn`** | `spawn f(&x)` directly, via `const p = &x`, via struct field, and via `getInner(&outer)` helper (`C1`); inner-scope `var` borrowed by task; task handle stored in outer `var` | `var` copied or `move`d into `spawn` and reassigned afterward; tasks borrowing `const table = buildTable()` built with `var` |
| **B, `C2` & parts** | `x += 1` or `defer x += 1` inside `scope` after `spawn f(&x)`; `getInner(&outer)` task borrow with `inner` mutated inside `scope` | `x += 1` before `scope`, concurrent `spawn` readers of `&x`, and `x += 1` after `scope`; `s.owned_field = v` preserving sibling moved-field flags |
