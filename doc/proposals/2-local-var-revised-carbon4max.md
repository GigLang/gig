# Proposal 2 (v3): Exclusive local `var` with one door to mutation

| | |
|---|---|
| Revises | [2-local-var-revised-fable5.2.md](2-local-var-revised-fable5.2.md) (Claude Fable 5.2) and [2-local-var.md](2-local-var.md) (Gemini 4 Carbon) |
| Reviews incorporated | [2-local-var-review-fable5.2.md](2-local-var-review-fable5.2.md) (`M1–M6`, `O1–O3`, `C1–C2`, `E1–E2`) and [2-local-var-review-carbon4max.md](2-local-var-review-carbon4max.md) (`R-G1`–`R-G5`) |
| Relates to | [1-simpler-language-revised-fable5.2.md](1-simpler-language-revised-fable5.2.md), [1-simpler-language-carbon4max.md](1-simpler-language-carbon4max.md), `UBIDECO/gig#2` |
| Author | Gemini 4 Carbon |
| Date | 2026-12-18 |
| Compiler state | `c79effb9` |
| Boundary | **Boundary B** — block-local exclusive `var` slots, staged (`Stage A0` $\to$ `Stage A` $\to$ `Stage B`) |

## 1. Summary and design rules

Proposal 2 reintroduces **`var` strictly for local variables**, together with `=`, all compound assignment
operators (`+=`, `-=`, `+%=`, `|=`, ...), mixed destructuring assignments, and `while (cond) : (step)`, while
keeping `&x` strictly read-only (`&T`), function parameters and struct fields immutable, and global `var`
forbidden.

This v3 specification adopts the safety-first architecture of
[2-local-var-revised-fable5.2.md](2-local-var-revised-fable5.2.md) and closes the five remaining container,
inner-origin, lexical-scope, and ownership gaps identified in
[2-local-var-review-carbon4max.md](2-local-var-review-carbon4max.md).

### Core design rules (`R1–R6`)

- **R1. One door to mutation.** The mutable address of a `var` exists in one place only: inside the commit step
  of an assignment (`A1`). Every other mention of a `var` that needs an address produces a read-only borrow
  (`&T` or `[]T`). Safe code never holds a mutable pointer of any kind.
- **R2. Evaluate, then commit.** Every assignment evaluates all place index expressions first, evaluates the
  right-hand side to a value second, and writes to storage last. No user expression runs between resolving a
  place's address and storing into it.
- **R3. Every borrow of a variable is a tracked loan, including inner borrows.** Each expression that takes the
  address of a `var` (or part of one) produces a non-exempt borrow value carrying both a direct loan on that
  place and any loans stored inside the variable (`slot_origins`).
- **R4. Loop analysis runs to a fixed point, fails closed, and mutates AIR only after convergence.** Both
  `while`/`for` and labeled `switch` loops iterate until abstract state converges; drop-marker erasure and
  runtime drop-flag rewrites happen once per function after convergence.
- **R5. Tasks see no mutable storage in Stage A.** In Stage A, `spawn` arguments may not carry a loan on any
  `var`. Stage B lifts this restriction once exclusivity has undergone dedicated adversarial testing.
- **R6. Owned values are replaced whole in Stage A.** Partial assignment (`x.f = v`, `x[i] = v`) applies only
  when the selected location is non-owned (`copy`) data and every traversed struct permits external field
  rebuild (`P3`).

### Ground invariants preserved (`G1–G6`)

- **G1.** A shared reference (`&T`, `[]T`) never observes its pointee change.
- **G2.** A function call `f(&x)` or `f(x)` can never mutate caller storage.
- **G3.** Zero ambient mutable state: `var` is illegal at file/container scope.
- **G4.** Mandatory initialization: `var x: T;` without `= init` is a compile error; `undefined` requires
  `unsafe`.
- **G5.** Explicit ownership: `unique` values move only at `move` (or return/break tail moves as today) and are
  destroyed at most once—or consumed on every path when `must_consume`.
- **G6.** Structured concurrency (`scope` / `spawn` / `join`) is free of data races.

---

## 2. Evolution across drafts (`v1` $\to$ `v2` $\to$ `v3`)

| Area | `2-local-var.md` (v1) | `2-local-var-revised-fable5.2.md` (v2) | This specification (v3) |
|---|---|---|---|
| Mutable slot access | Patch `.address_of` and `localVarRef` | **R1:** commit-only result location; dedicated `var_borrow` everywhere else (`M5`) | Kept (`R1`) |
| Assignment evaluation order | RHS-first on plain `x = e` only | **A1:** indices $\to$ RHS value $\to$ commit across `=`, `op=`, and destructuring (`M6`) | Kept (`A1`), plus explicit `wipe_on_drop` temporary wipe (`R-G5`) |
| Direct `&x` borrow tracking | Reused `make_ptr_const` (skipped by `binding_ptrs`) | Non-exempt `var_borrow` instruction (`M1`) | **Fixed (`R-G2`):** `var_borrow` also propagates `slot_origins` into `origins` and `pointee_origins` for `deref` call summaries |
| Element + field path `arr[i].f = v` | `ptr_place orelse slot_root` (orphan place) | **P5:** exclusivity place stops at first `[i]` (`M2`) | Kept (`P5`) |
| Self-referential store `u = .{ .b = &u.a.p }` | Implicitly order-dependent | **X3b:** assigned value cannot carry loan overlapping destination (`M3`) | Kept (`X3b`) |
| Container field guard | Separate `I2` (`containsRawPtr`, `unsafe_init`) & `I3` (`deinit`) | **P3:** reuse `gigRequireSafeContainerInit` + `girGigUniqueUpdate` (`E2`) | **Fixed (`R-G1`):** guard on `unsafe_init`, `hasDirectRawPtrField` (not transitive `containsRawPtr`), `must_consume`, and custom `deinit`; add `unsafe_init` to `File`, `Dir`, `Child` |
| Inner block escape `outer = &inner` | Relied on `Check.zig:2445` (`Air.block` depth) | Same (`X5`) | **Fixed (`R-G3`):** AST lexical depth on `var` slots + block-exit `gig_var_end` loan check (immune to `Air.block` elision / `-fstrip`) |
| Loop convergence & `gig_drop` erasure | `.loop` fixed-point; in-pass `eraseMarker` | Fixed-point on `.loop` & `.loop_switch_br` (`M4`); defer `gig_drop` (`O1`) | **Refined (`R-G4a`):** keep in-pass `PathState` drop transitions & non-moved borrow checks; defer verdicts, erasure & flags to post-convergence |
| Re-initializing owned `var` with `null` | Missed `Check.zig:2492` (`toIndex() != null`) | Flagged in review `O3`, omitted in v2 text | **Fixed (`R-G4b`):** commit re-initializes affine place & clears drop flags even for interned constants (`null`) |
| `defer` / `errdefer` rule (`V6`) | Forbade mutating `x` after `defer` named `x` | Dropped so `errdefer` rollback counters work (`E1`) | Kept dropped |
| Concurrency (`spawn` & `var`) | Allowed in Stage 1 via `B2` | **C1:** Stage A forbids `var` loans in `spawn`; Stage B enables `C2` | Kept (`C1` made airtight by `R-G2` `slot_origins` propagation) |

---

## 3. Surface syntax and places

### 3.1 Declarations (`V1–V4`)

```gig
var sum: u64 = 0;
var carry = @as(u64, 0);
comptime var i: usize = 0;
var a: u32, const tag = nextPair(seed); // declarations inside a destructuring statement
```

- **V1. Local-only.** `var` is permitted only as a local declaration inside a function body, `test` block, or
  `comptime` block. It is a compile error at file/container scope (`"global mutable variables are not permitted
  in Gig; use 'const'"`), on function parameters, on struct/union fields, and on `|x|` payload captures.
- **V2. Mandatory initialization.** `var x: T;` without `= expr` is a compile error. `var x: T = undefined;`
  emits `gig_undef` and requires `unsafe`, identically to `const`.
- **V3. Unused, unmutated, shadowing, and nested-container checks.** A `var` that is never assigned after its
  declaration is a compile error (`"local variable is never mutated; consider using 'const'"`). Unused variables,
  lexical shadowing, and referencing a runtime `var` from inside a nested `struct`/`union`/`enum` declaration
  remain compile errors (`AstGen.zig:3453, 3531, 8684`).
- **V4. `comptime var`.** `comptime var` is evaluated entirely by Sema's compile-time interpreter. A pointer to
  `comptime var` memory cannot reach runtime values (`Sema.validateRuntimeValueEx`, `src/Sema.zig:35438–35489`).

A `defer` or `errdefer` block reads a `var` when the deferred code executes, enabling standard rollback counters
without ghost state:

```gig
var done: usize = 0;
errdefer for (0..done) |i| undo(i);
while (done < n) : (done += 1) try step(done);
```

### 3.2 Places (`P1–P5`)

An assignment target (`Place`) is defined by the grammar:

```
Place     <- VariableName PlaceStep*
PlaceStep <- '.' FieldName / '[' Expr ']'
```

- **P1. Root binding.** `VariableName` must resolve to a `var` declared in the current function (or current
  `comptime` evaluation).
- **P2. Structural steps only.** A `.name` step selects a field of a `struct` or tuple. A `[i]` step selects an
  element of a fixed-size array `[N]T` or `@Vector(N, T)` (runtime bounds-checked in safe code; disabling safety
  via `@setRuntimeSafety(false)` requires `unsafe`, `Sema.zig:5877`). Nothing else is a safe place:
  - `p.*` on `&T` and `sl[i]` on `[]T` are rejected (`"cannot assign to constant"`);
  - `s.len` and `s.ptr` on a slice `var s: []T` are not places (safe code reslices via `s = s[a..b]`);
  - `opt.?` and union payload fields `u.variant` are not places in Stage A (replace the whole value:
    `opt = null`, `u = .{ .other = v }`);
  - raw pointer writes (`raw_ptr.* = v`, `raw_ptr[i] = v`) are not `var` places and continue to require
    `unsafe`.
- **P3. Module-encapsulated container invariants.** Outside `unsafe` and outside the source file that defines
  struct type `S`, a `.field` step through `S` is permitted **only** if all four of the following hold for `S`:
  1. `S` does **not** declare `pub const unsafe_init = true`;
  2. `S` has **no direct raw-pointer field** (`!S.hasDirectRawPtrField(zcu)`, `src/Type.zig:239`);
  3. `S` is **not** marked `must_consume`;
  4. `S` does **not** declare a custom destructor (`pub fn deinit(self: unique S) void`, `gigLookupDeinit(S) ==
     null`).

  *Why direct rather than transitive raw pointers:* If `Conn` is a user struct with `alloc: std.mem.Allocator`,
  `buf: OwnedSlice(u8)`, and `bytes_sent: usize` (and no custom `deinit` or `unsafe_init`), `Conn` has **no**
  direct raw pointer—so `conn.bytes_sent += n` is allowed, whereas `conn.buf.len = 99` steps through
  `OwnedSlice(u8)` (which has a direct `*raw u8` field and custom `deinit`) and is rejected. Meanwhile, OS
  handles like `std.fs.File`, `std.fs.Dir`, and `std.process.Child` are protected by both `must_consume` and
  `unsafe_init`, preventing safe code from forging or overwriting raw descriptors (`f.handle = 0`).
- **P4. Whole-value ownership in Stage A.** If a place has one or more `PlaceStep`s (`x.f`, `x[i]`, ...), the
  type of the selected location must not be `unique` (`!loc_ty.isAffine(zcu)`). The root variable `x` itself
  *may* be `unique` (e.g. `conn.bytes_sent += n` on a `unique Conn` satisfying `P3`). Replacing an owned field
  uses `with(move x, .{ .f = new_f })` or whole-variable assignment `x = ...`.
- **P5. Exclusivity place of a path.** For borrow checking (`X1–X3`), the place `P` of an assignment is the root
  `var` followed by its **leading `.field` steps up to (and excluding) the first `[i]` element step**. Array and
  vector elements share their array place: the exclusivity place of `m.rows[i].x = v` is `m.rows`.

### 3.3 Assignment statements and `while` continue step

```gig
place = expr;
place op= expr;
place0, _, const c, var d = expr;
while (cond) : (i += 1) body
```

Supported compound operators (`op=`):

| Category | Operators |
|---|---|
| Checked / wrapping / saturating add & sub | `+=`, `+%=`, `+\|=`, `-=`, `-%=`, `-\|=` |
| Multiply, divide, remainder | `*=`, `*%=`, `*\|=`, `/=`, `%=` |
| Bitwise & shifts | `<<=`, `<<\|=`, `>>=`, `&=`, `^=`, `\|=` |

All assignments are statements (`void`). In `while (cond) : (step) body`, `step` runs at the end of the body and
on `continue`, never on `break` or early `return`/`try`.

Value iterations copy at entry (`AstGen.zig:7221, 7720`): `for (arr) |x|` over an array `var arr` iterates the
snapshot of `arr` taken when the loop starts, and `switch (u) |v|` captures a copy of `u`'s payload (`|*p|`
captures borrow `&u` / `&arr` via `X2` and therefore block mutation of `u` / `arr` while `*p` is live).

---

## 4. Assignment evaluation order (`A1–A4`)

- **A1. Uniform three-step order (applies to `=`, `op=`, and destructuring):**
  1. **Indices:** Evaluate all index expressions inside target places left to right, each once, performing
     runtime bounds checks immediately.
  2. **Right-hand side:** Evaluate the right-hand side expression to a temporary value. Its expected result type
     is the static type of the target place(s), computed without forming a pointer into the variable. The
     variable's backing slot is never passed as the result location.
  3. **Commit:** Left to right across targets:
     - for a new `const` or `var` binding in a destructuring statement, initialize the new binding;
     - for `_`, discard (rejecting `unique` values unless explicitly dropped/consumed as today);
     - for an existing `var` place: if the target is a whole `unique` variable, destroy any value it still owns
       (`O1`); write the new value to the resolved slot/element; clear moved drop flags on the written place
       (`O2`); if the step-2 temporary has a `wipe_on_drop` type, volatile-wipe that temporary (`W5`).
- **A2. Compound assignment.** `p op= e` is equivalent to `p = p op e` with the index expressions of `p`
  evaluated once in step 1: `p`'s old value is loaded before `e` runs, and arithmetic/shift checks (overflow,
  division by zero) occur in step 2 before any store.
- **A3. Infallible commit.** In Stage A, step 3 performs no bounds, tag, or error checks. The only user code
  that can run during step 3 is the `deinit` of an overwritten whole `unique` variable (`O1`), which receives
  the old value by value and has no reference to the `var` slot.
- **A4. Permitted in-place optimization.** When the target is a whole variable of plain non-borrow data (or
  `wipe_on_drop` plain data), and `rhs` neither references the target variable nor contains an early exit
  (`try`, `break`, `continue`, `return`), the compiler may construct `rhs` directly into the variable's slot,
  avoiding a copy (and avoiding any extra `wipe_on_drop` temporary).

Consequences of `A1`:
- `p = .{ .x = p.y, .y = p.x };`, `a, b = .{ b, a };`, and `x, y = .{ move y, move x };` are exact swaps;
- if `rhs` exits early via `try`, `break`, or `return`, every target variable retains its prior value and
  ownership state untouched;
- `x = next(&x);` succeeds whenever `next`'s return type/summary does not retain a borrow of `x`.

---

## 5. Exclusivity, inner origins, and lexical scope (`X1–X6`)

**Core rule:** *A variable, or a part of it, cannot be assigned while a borrow overlapping it may still be used,
nor assigned a value that borrows from the overwritten place itself or from a shorter-lived scope.*

- **X1. Tracked places.** Every runtime `var` slot is a tracked `Place` in `Check.zig` regardless of whether its
  type is `copy` or `unique`. Its `.field` projections form child places via `fieldPlace`; `[i]` projections map
  to the enclosing array/variable place (`P5`). Two places *overlap* iff they are equal or one is an ancestor of
  the other (`placesOverlap`, `Check.zig:1652`).
- **X2. Non-exempt borrow instruction with inner-origin propagation (`R-G2`).** Every expression that takes the
  address of a `var` or part of a `var` (`&x`, `&x.f`, `&x[i]`, `x[a..b]`, array-to-slice coercion, method
  auto-borrow `x.m()`, or pointer capture `|*e|`) emits a dedicated read-only borrow (`var_borrow`) that:
  1. is **never** added to `binding_ptrs` (`Check.zig:1748`);
  2. records a loan (`LoanSet`) on the borrowed place `P` (stopping at the array place on `[i]`);
  3. sets `local_slot_root[inst] = var_root` and merges `state.slot_origins[var_root]` (and field-specific
     `slot_origins` if present) into **both** `state.origins[inst]` and `state.pointee_origins[inst]`.

  Item 3 ensures that if `outer` holds `&inner`, calling a helper `fn get(o: &Outer) &Inner { return o.inner; }`
  (`direct_mask = 0, deref_mask = 1`) computes `pointeeValueOrigin(&outer)` (`Check.zig:2015`) with
  `loan(inner)` intact—preventing both wild reads (`X3a`) and `spawn` race bypasses (`C1`).
- **X3. Commit exclusivity check.** A commit to place `P` is rejected when:
  - **(X3a)** any value carrying a loan overlapping `P` is live after the commit (`isLiveAfterNormal` or
    `isLiveAfterDrop`, including `scope_spawns` liveness until `gig_scope_end` and loop back-edge liveness); or
  - **(X3b)** the value being stored carries a loan overlapping `P` (rejecting self-referential stores such as
    `u = .{ .b = &u.a.p }`).
- **X4. Borrow flow and monotonic slot origins.** Loans propagate through aggregates, calls (`region(...)`
  contracts and inferred `GigReturnSummary`), and `slot_origins`. Assigning a borrow-carrying value into a `var`
  merges its `Origin` into `slot_origins[var_root]` (`Check.zig:2458`). *(Documented Stage A conservatism: after
  `s = &a; s = &b;`, `s` retains `loan(a)` for as long as `s` is live. Stage B may replace `slot_origins` on
  whole-variable overwrites.)*
- **X5. Lexical declaration-scope validity (`R-G3`).** A value stored into `var v` must outlive `v`'s
  declaration site (`Check.zig:2445`):
  1. `slot_env[v]` records `AstGen`'s **source lexical block depth**, `active_regions`, and `active_scopes`
     (not surviving `Air.block` count, which `AstGen.zig:2861` and `Sema.zig:5546` elide in unlabeled or
     `-fstrip` blocks);
  2. at the end of every lexical block that declares one or more runtime `var`s, `AstGen` emits a retirement
     marker (`gig_var_end`) for each such `var`, and `Check.zig` runs
     `checkNoLiveBorrow(state, var_slot, inst, null, "end scope of")`. Thus `{ var inner: u32 = 1; outer =
     &inner; }` followed by any use of `outer` is rejected across all optimization and strip modes.
- **X6. Interaction with `move`, `freeze`, and `deinit`.** Existing `checkNoLiveBorrow` checks on moving,
  freezing, or dropping a `unique` value see all `X2` loans without change.

---

## 6. Loops (`L1–L4`)

- **L1. Fixed-point iteration.** `Check.zig` analyzes both `while`/`for` loops (`.loop`, `Check.zig:3575`) and
  labeled-`switch` loops (`.loop_switch_br`, `Check.zig:3456`) by iterating from the join of the loop-entry
  state and all back-edge states until `PathState.mergeChanged` (`Check.zig:436`) reports no change in `places`,
  `parted`, `dropped`, `origins`, `pointee_origins`, or `slot_origins`.
- **L2. Fail closed.** No loop analysis silently stops and adopts an unconverged state. If a defensive iteration
  ceiling (e.g. 1,024 rounds) is ever reached, compilation fails with a diagnostic.
- **L3. Two-phase drop resolution (`R-G4a`).**
  - **During fixed-point rounds (`checkBody`):** `.gig_drop` performs only functional/path-state transitions and
    safety checks: checking `drops_run` + `wasDropped` for outer values destroyed inside a loop
    (`Check.zig:2618`), running `checkNoLiveBorrow` whenever `place_state` is `.initialized` or `.maybe_moved`,
    recording `seen_drop_state[inst] = join(seen_drop_state[inst], place_state)`, and marking `place` `.moved` /
    `dropped` in `state`. It **never** calls `eraseMarker`, mutates `air_extra`, allocates `Flags`, or emits
    premature `must_consume` errors on unconverged first-pass states.
  - **After `checkBody` completes for the function:** For each reachable `.gig_drop` instruction, inspect its
    converged `seen_drop_state[inst]`:
    - `.moved` / `.empty` $\to$ `eraseMarker(inst)`;
    - `.initialized` $\to$ reject if `must_consume` or `in_tail != 0`; otherwise keep unconditional drop;
    - `.maybe_moved` $\to$ reject if `must_consume` or `in_tail != 0`; otherwise allocate/lookup
      `flag_of_place[place]` and rewrite payload to `Air.GigDrop.conditional`.
- **L4. Balanced regions and scopes.** Any `scope` or `region` opened inside a loop body must be closed before
  every back-edge (`.repeat` / `.switch_dispatch`).

---

## 7. Owned (`unique`) variables (`O1–O6`)

- **O1. Post-RHS, pre-store drop on whole-variable assignment.** On `x = e` where `x` has an affine (`unique`)
  type, step 2 evaluates `e` (which may contain `move x`), and step 3 emits a pre-store `.gig_drop` on `x`
  before storing the new value:
  - if `x` was moved on every path (`buf = try buf.append(b)`), converged `seen_drop_state` is `.moved` and the
    pre-store `.gig_drop` is erased (`L3`);
  - if `x` is still `.initialized` (`buf = Buf.init(alloc)`), the old value's destructor runs (or fails at
    compile time if `must_consume`);
  - if `x` is `.maybe_moved`, the destructor runs conditionally under `x`'s runtime drop flag (or fails at
    compile time if `must_consume`).
- **O2. Re-initialization and runtime drop-flag reset (`R-G4b`, `R-G5b`).** Every commit store to an affine
  place `P`—**including interned compile-time constants such as `null` where `val_ref.toIndex() == null`**—calls
  `placeRedefined(state, P)`, sets `state.places[P] = .initialized`, and records `P` (plus any flagged
  descendants inside `P`, via `place_children`) in `Flags.stores`. `Lower.zig` emits `flag = false` at the
  commit store for each recorded flag, maintaining the invariant `flag == true iff place is currently moved out`
  across branches and loops without disturbing sibling fields when Stage B introduces partial owned writes.
- **O3. No borrow from destroyed old value.** Because the new value already exists when `O1` destroys the old
  value, both `O1`'s `checkNoLiveBorrow(..., "drop")` and `X3b` reject `x = borrowFromOld(&x)`.
- **O4. Partial moves (`move x.f`).** Moving an owned field out of a plain struct `var x` marks `x` `parted` as
  today. Reading `x`, moving `x`, or assigning a plain field of a moved/parted `x` is rejected until a
  whole-variable assignment `x = new_x` drops any remaining unmoved sibling fields and redefines `x`.
- **O5. `tail return`.** Unchanged: a `unique` `var` that is `.initialized` or `.maybe_moved` at `tail return`
  blocks the tail call (`Check.zig:2652`); `tail return step(move x);` leaves `x` `.moved` and succeeds.
- **O6. Compound operators.** `+=`, `-=`, etc. apply only to numeric and vector types (`copy`).

---

## 8. Structured concurrency (`C1–C3`)

- **C1 (Stage A — structural task isolation).** At `gig_spawn`, `Check.zig` inspects the full `Origin` of every
  argument (including inner `slot_origins` propagated through `var_borrow` and `deref` call summaries per `X2`).
  If `arg_origin.loans` contains a loan on **any** `var` place (or descendant thereof), `gig_spawn` fails
  compilation (`"spawned task cannot borrow mutable local variable; bind to 'const' first"`). Tasks therefore
  borrow only immutable `const`s, parameters, and `frozen` values, preserving today's structural race-freedom
  argument:
  ```gig
  const table = buildTable(); // uses `var` freely inside `buildTable`
  const total = scope(io) blk: {
      const t0 = spawn sumHalf(&table, 0, io);
      const t1 = spawn sumHalf(&table, 1, io);
      break :blk (join t0) + (join t1);
  };
  ```
- **C2 (Stage B — scoped read sharing of outer `var`s).** Lift `C1` and rely on `X3a` + `scope_spawns`
  (`Check.zig:1132–1136`), which keeps every `spawn` argument's loans live until `gig_scope_end` (which is
  registered before user `defer`s inside the `scope` body, `AstGen.zig:1454–1464`, so `defer x += 1;` inside
  `scope` is also rejected).
- **C3 (Both stages).** A `var` declared inside `scope(io)` cannot be borrowed by a task of that `scope`
  (`Check.zig:2787`), and a task handle cannot be stored into a `var` declared outside its `scope` (`X5`).

---

## 9. Relation to Proposal 1 (`1-simpler-language-revised-fable5.2.md`)

| Proposal 1 item | Resolution with Proposal 2 (v3) |
|---|---|
| **F3 (`for` fold), F4 (scan), F5 (`while` state), Stages 2a & 2b** | **Dropped.** Ordinary `var` + `for` and `while (cond) : (i += 1)` express single and multi-variable folds, carry scans, early `continue`, and shrinking-slice loops cleanly, and reclaim `: (...)` after `while`. |
| **F1 (array-producing `for`) & F2 (`..x`, `..@splat(v)`)** | **Kept.** Essential for `[N]unique T` (which cannot be `@splat`-initialized in a `var`) and concise pure array expressions. |
| **F6 (tuple/array `join`), F8 (`unsafe(e)`), F9 (`(A, B)`), F10 (`frozen` receiver), F12, F14** | **Kept, orthogonal.** |
| **F7 (`with` pre-move evaluation order)** | **Kept**, and plays a primary role in Stage A as the way to update an owned struct field (`P4`). Update `girGigUniqueUpdate` (`Sema.zig:36708`) to use `P3`'s exact predicate (`hasDirectRawPtrField` + `unsafe_init` + `must_consume` + `deinit`) so `with` and `.field =` share one exact boundary. |
| **F11 (`wipe_on_drop`)** | **Kept, plus rule `W5` (`R-G5a`):** When `A1` step 2 materializes a `wipe_on_drop` value into an anonymous temporary (i.e. when `A4` does not build in place), step 3 emits a `gig_drop` on that temporary immediately after copying into the `var` slot. |
| **Stage 0 (`std.mem` array helpers + handle guards)** | Guard `arrayWith`/`arrayGenerate*`/`arrayFromSlice` against `unique` `T` and rewrite them safely with `var` (zero `unsafe`, full `comptime` support) once Stage A lands; in Stage A0 also add `pub const unsafe_init = true` to `std.fs.File`, `std.fs.Dir`, and `std.process.Child` (`R-G1`). |

---

## 10. Representative examples

```gig
// 1. Straight-line PRNG, hasher, and unique builder without s0..sN chains
pub fn buildPacket(alloc: std.mem.Allocator, seed: u64, payload: []u8) !unique std.ArrayList(u8) {
    var rng = std.Random.DefaultPrng.init(seed);
    rng, const nonce = std.Random.int(move rng, u32);

    var h = std.hash.Wyhash.init(nonce);
    h = h.update(payload);
    const digest = h.final();

    var out = std.ArrayList(u8).init(alloc);
    out = try out.appendSlice(std.mem.asBytes(&nonce));
    out = try out.appendSlice(payload);
    out = try out.appendSlice(std.mem.asBytes(&digest));
    return out;
}

// 2. Carry-scan limb MAC (decaf448)
fn macRow(a_i: u32, b: [16]u32, win: [16]u32) ([16]u32, u64) {
    var limbs: [16]u32 = @splat(0);
    var carry: u64 = 0;
    for (0..16) |k| {
        const prod: u64 = @as(u64, a_i) * b[k] + win[k] + carry;
        limbs[k] = @truncate(prod & LIMB_MASK);
        carry = prod >> LIMB_BITS;
    }
    return .{ limbs, carry };
}

// 3. Safe, comptime-compatible std.mem.arrayWith (replaces unsafe Scratch; P4 rejects unique T)
pub fn arrayWith(comptime T: type, comptime N: usize, a: [N]T, idx: usize, val: T) [N]T {
    var out = a;
    out[idx] = val;
    return out;
}

// 4. Shrinking-slice parser loop
pub fn countLines(input: []u8) usize {
    var rest = input;
    var lines: usize = 0;
    while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
        lines += 1;
        rest = rest[nl + 1 ..];
    }
    if (rest.len > 0) lines += 1;
    return lines;
}
```

---

## 11. Staged implementation plan

### Stage A0: Checker and `lib/std` groundwork (zero surface-language change)

1. **`lib/std` handle encapsulation (`R-G1`):** Add `pub const unsafe_init = true;` to `std.fs.File`
   (`lib/std/fs/File.gig`), `std.fs.Dir` (`lib/std/fs/Dir.gig`), and `std.process.Child`
   (`lib/std/process/Child.gig`), and audit `lib/std` for any internal call sites outside those files that
   construct raw handle literals without `unsafe`.
2. **Unified fail-closed loop fixed-point (`L1`, `L2`, `L4`):**
   - In `Check.zig` `.loop` (`3575`) and `.loop_switch_br` (`3456`), iterate on joined head + back-edge states
     until `!mergeChanged`, failing compilation if a hard cap (1,024 rounds) is hit.
   - Check `active_regions_at_entry` at `.repeat` (`Check.zig:3599`) alongside `active_scopes_at_entry`.
3. **Two-phase `gig_drop` resolution (`L3`, `R-G4a`):**
   - Keep `PathState` updates (`places`, `dropped`, `parted`), `drops_run` + `wasDropped`, and non-moved
     `checkNoLiveBorrow` inside `checkBody`, accumulating `seen_drop_state[inst]` across rounds.
   - Move `must_consume` / `in_tail` diagnostics, `eraseMarker`, `Air.GigDrop.conditional` payload rewrites, and
     `flag_of_place` allocation to a post-`checkBody` finalization pass over `seen_drop_state`.

*Gate:* The entire existing compiler and `lib/std` test suite passes unchanged (except rejecting any accidental
safe `File{ .handle = ... }` literal outside `File.gig`).

### Stage A: Core local `var` and `op=`

1. **Frontend (`tokenizer.zig`, `Ast.zig`, `Parse.zig`, `AstRlAnnotate.zig`):**
   - Restore `.keyword_var`, all 16 compound-assignment tokens, `.assign_*` AST tags, `Parse.assignOpNode`,
     local `parseVarDeclProto(.keyword_var)`, and `parseWhileContinueExpr`.
   - Reject `.keyword_var` in `parseGlobalVarDecl` with a dedicated Gig diagnostic (`V1`).
   - Syntactically validate assignment LHS places (`P1`, `P2`) with targeted diagnostics (e.g. suggesting
     `s = s[a..b]` on `s.len = n`).
2. **`AstGen.zig`:**
   - Add `.rl = .var_commit_slot` (requested *only* by `A1` step 3). `localVarRef` returns the mutable
     `local_ptr.ptr` and sets `used_as_lvalue = true` **only** for `.var_commit_slot`; for `.ref`,
     `.ref_const`, and `.ref_coerced_ty` on a `var`, emit GIR `.gig_var_borrow` (`R1`, `X2`).
   - Lower `assign`, `assignOp`, shift-assign, and destructuring through one helper implementing `A1` (indices
     left-to-right $\to$ RHS value $\to$ per-target commit marker carrying `(var_slot, leading_field_indices,
     elem_and_trailing_steps, rhs_val)`), emitting pre-store `.gig_drop` when the whole `var` may be affine
     (`O1`) and post-store `.gig_drop` on the RHS temporary when `wipe_on_drop` applies (`W5`).
   - Emit `.gig_var_init_done` after a `var`'s initializer completes, `.gig_drop` (`is_ptr = true`) in a drop
     defer scope for potentially affine `var`s, and `.gig_var_end` at lexical block exit for all runtime `var`s
     declared in that block (`X5`, `R-G3`), recording AST lexical block depth on `.alloc_mut` /
     `.alloc_inferred_mut`.
3. **`Sema.zig`:**
   - Lower `.gig_var_borrow` to an AIR instruction (or tagged `.ptr_cast` recorded in `sema.gig_var_borrows` so
     it never folds as a comptime-immutable `make_ptr_const` and never enters `binding_ptrs`).
   - Enforce `P2`, `P3` (`unsafe_init`, `hasDirectRawPtrField`, `must_consume`, `gigLookupDeinit`), and `P4`
     (`!loc_ty.isAffine`) on every commit step; share the `P3` helper with `girGigUniqueUpdate` (`F7`).
   - Record runtime `var` `.alloc`s (with their AST lexical depth) and commit instructions (with their `P5`
     field path) in `Sema` tables passed to `Check.zig`.
4. **`Gig/Check.zig` & `Gig/Lower.zig`:**
   - Register `var` `.alloc`s in `var_slot_ptrs` (`isTrackedPlace == true`) using recorded AST lexical depth in
     `slot_env` (`X1`, `X5`).
   - Handle `var_borrow` per `X2` (`R-G2`: never in `binding_ptrs`; add loan on `P`; set `local_slot_root` and
     merge `slot_origins` into both `origins` and `pointee_origins`).
   - At commit stores: resolve `P` from the recorded `P5` field path; enforce `X3a` (`checkNoLiveBorrow`) and
     `X3b` (check `val_origin.loans` does not overlap `P`); run `X5` (`checkOriginValidAt`) and `slot_origins`
     merge; unconditionally re-initialize affine `var` places (`val_ref.toIndex() == null` included, `R-G4b`)
     and record `P` + flagged descendants in `Flags.stores` (`O2`).
   - Assert that any store to a `var` slot after `.gig_var_init_done` that is not a recorded commit is an ICE.
   - At `.gig_var_end`: run `checkNoLiveBorrow(state, var_slot, inst, null, "end scope of")` (`X5`).
   - At `.gig_spawn`: enforce `C1` against `arg_origin.loans`.
   - In `Lower.zig`: emit `store(flag_alloc, .bool_false)` for every flag listed in `l.flags.stores.get(inst)`.

### Stage B: Incremental relaxations (separate review & test gates)

1. **`C2`:** Allow `spawn` tasks to read outer `var`s under `X3a` + `scope_spawns` liveness until
   `gig_scope_end`.
2. **Owned parts (`x.f = owned_v`, `x[i] = owned_v`):** Canonical `fieldPlace` re-initialization, sibling-aware
   `parted` clearing, and descendant-only `O2` flag clearing.
3. **Union/optional payload steps (`u.active = v`):** Checked tag verification before step 3 commit.
4. **Strong origin updates:** Replace (rather than merge) `slot_origins[x]` on unconditional whole-variable
   overwrites outside loops.

---

## 12. Verification status of earlier assumptions

Every item from Section 12 of `2-local-var-revised-fable5.2.md` has been verified against `c79effb9`:

| # | Earlier assumption | Status in v3 |
|---|---|---|
| 1 | Loan tracking completeness on plain data | Verified in `Type.containsBorrow` (`Type.zig:358`); `R-G2` hole closed by `X2` item 3 (`slot_origins` $\to$ `pointee_origins`). |
| 2 | Static place type without index evaluation | Verified (`P2` restricts `[i]` to `[N]T` / `@Vector(N, T)`). |
| 3 | Safe bounds checks cannot be disabled | Verified (`Sema.girSetRuntimeSafety`, `Sema.zig:5877–5879`). |
| 4 | `for (arr) \|x\|` and `switch (u) \|v\|` copy on entry | Verified (`AstGen.zig:7221, 7720`; `Sema.girElemPtr` `10034`). |
| 5 | `comptime var` pointers cannot reach runtime | Verified (`Sema.validateRuntimeValueEx`, `Sema.zig:35438–35489`). |
| 6 | Backends allow mutation of `&T` slot when unborrowed | Verified (`FuncGen.zig:5017`, `codegen/c.zig:3276`). |
| 7 | `Stage A0` preserves verdicts on today's suite | Verified once `L3` keeps in-pass `PathState` transitions (`R-G4a`). |
| 8 | Struct-literal / `with` predicates suffice for `P3` | Replaced by verified 4-part `P3` predicate + `File`/`Dir`/`Child` `unsafe_init` (`R-G1`). |

---

## 13. Required test matrix

| Stage & area | Must be rejected at compile time | Must compile and run (LLVM, `-ofmt=c`, `-fstrip`, `comptime`) |
|---|---|---|
| **A0, groundwork** | 17-variable borrow rotation escaping an inner `region` in both `while` and `continue :sw` labeled `switch`; `std.fs.File{ .handle = 0 }` outside `unsafe` | Full existing compiler & `lib/std` test suite unchanged |
| **A, declarations (`V1–V4`)** | Top-level `var`; `fn f(var x: u32)`; uninitialized `var x: u32;`; safe `var x: u32 = undefined;`; never-mutated `var`; shadowing; nested-struct reference to outer `var`; runtime escape of `&comptime_var` | Explicit and inferred `var`; `comptime var`; mixed destructuring `var a, const b = ...`; `errdefer for (0..done) \|i\| undo(i)` rollback |
| **A, places & containers (`P1–P5`, `R-G1`)** | `s.len = n`; `s.ptr = p`; `p.* = v`; `sl[i] = v` on slice; `u.a = v` on union; `opt.? = v`; `file.handle = 0` on `std.fs.File`/`Dir`/`Child`; field write on `unsafe_init`, direct-raw-ptr (`OwnedSlice.len = 1`), or custom-`deinit` struct outside defining file; owned field write `s.owned = v` | `state.grid[r][c] ^= m`; `conn.bytes_sent += n` where `Conn` holds an `Allocator` and `OwnedSlice(u8)` (`R-G1` regression check); in-file field mutation inside defining module |
| **A, evaluation order (`A1–A4`)** | | `a, b = .{ b, a }`; `x, y = .{ move y, move x }`; `p = .{ .x = p.y, .y = p.x }`; failing `try` in RHS leaves `var` value & ownership intact; `x += blk: { x = 5; break :blk 1; }`; place index evaluated once; `for (arr) \|x\|` iterates entry snapshot |
| **A, exclusivity & scope (`X1–X6`, `R-G2`, `R-G3`)** | `const p = &x; x += 1; return p.*;`; `const view: []Pt = &pts; pts[0].x = 9; return view[0].x;`; `u = .{ .b = &u.a.p }`; `getInner(&outer)` `deref`-summary borrow live across `inner = ...` (`R-G2`); `\|*e\|` capture live across `arr[0] = ...`; `{ var inner: u32 = 1; outer = &inner; }` + read of `outer` under both Debug and `-OReleaseFast -fstrip` (`R-G3`); inner `region` borrow stored in outer `var` | `inspect(&x); x += 1;`; `x = next(&x)`; `pair.b += 1` while `&pair.a` is live; shrinking-slice `while` loop preserving `region` return summary |
| **A, owned & `wipe_on_drop` (`O1–O6`, `R-G4`, `R-G5`)** | Overwriting `must_consume` `var` (straight-line and in `O1` loop); move in loop without reassignment on all back-edges; `tail return` while `unique` `var` is live; `x = borrowOld(&x)` | `buf = try buf.append(x)` in loop (0 leaks / 0 double-frees on `Ok` & `Err`); review-`O1` loop (`consume(move buf); while (...) { buf = init(); }`) drops every iteration's value once; `if (c) close(move opt); opt = null;` clears drop flag (`R-G4b`); `wipe_on_drop` assignment wipes step-2 temporary (`R-G5a`) |
| **A, concurrency (`C1`, `R-G2`)** | `spawn f(&x)` directly, via `const p = &x`, via struct field, and via `getInner(&outer)` `deref`-summary helper (`R-G2`); inner-scope `var` borrowed by `spawn`; task handle stored in outer `var` | `var` copied or `move`d into `spawn` and reassigned afterward; tasks concurrently borrowing `const table = buildTable()` built using `var` |
| **B, `C2` & owned parts** | `x += 1` or `defer x += 1` inside `scope` after `spawn f(&x)` | `x += 1` before `scope`, concurrent `spawn` readers of `&x`, and `x += 1` after `scope` drains; `s.owned_field = new_val` with sibling moved field intact (`R-G5b`) |
