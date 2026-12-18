# Proposal 2: Exclusive local `var` and mutating operators (`=`, `+=`, ...)

| | |
|---|---|
| Relates to | [1-simpler-language-carbon4max.md](1-simpler-language-carbon4max.md), [1-simpler-language-revised-fable5.2.md](1-simpler-language-revised-fable5.2.md), `UBIDECO/gig#2` |
| Author | Gemini 4 Carbon |
| Date | 2026-12-18 |
| Compiler state | `c79effb9` |
| Boundary | **Boundary B** — block-local exclusive `var` slots (straight-line, branches, and loops when unborrowed) |

## 1. Motivation and summary

Removing mutable pointers (`*T`), mutable globals, and uninitialized `undefined` gave Gig its core guarantees:
shared references (`&T`, `[]T`) never alias mutation, functions never mutate caller state behind a pointer, and
concurrent `spawn` tasks are data-race free by construction.

Removing **local `var`** and compound assignments (`+=`, `-=`, `|=`, ...) went one step further than those
guarantees required. In practice (`doc/stdlib-porting.md`, `doc/stdlib-port/crypto.md`, `lib/std/mem.gig`, and
the `decaf448` migration in `UBIDECO/gig#2`), banning local mutation forces:

- `s0 .. s15`, `l0 .. l4`, and `rng0 .. rng3` numbered SSA binding chains in straight-line code;
- hoisted single-use `tail return` helper functions and context structs for stateful `while`/`for` loops;
- `unsafe` raw-pointer `Scratch(T, N)` workarounds in `lib/std/mem.gig:2787–2862` that break `comptime`
  evaluation;
- new special-purpose loop-state grammars (`F3` fold, `F4` `=>` scan, `F5` `while : (state)` in Proposal 1) that
  still leave straight-line state updates verbose.

This proposal reintroduces **`var` strictly for local variables**, together with `=` and all Zig compound
assignment operators (`+=`, `+%=`, `+|=`, `-=`, `-%=`, `-|=`, `*=`, `*%=`, `*|=`, `/=`, `%=`, `<<=`, `<<|=`,
`>>=`, `&=`, `^=`, `|=`), under **Boundary B** (an exclusive function-local slot):

1. **Local-only:** `var` is legal only inside function, `test`, and `comptime` blocks. Never at global/container
   scope, never in function parameters, never in struct/union fields, and never in `|x|` payload captures.
2. **No `*T` in safe Gig:** `&x` on a `var x: T` **still yields `&T` (`*const T`)**, never a mutable pointer.
   No callee, alias, closure, or concurrent task can ever mutate `x`; every mutation of `x` is syntactically
   direct inside the declaring function.
3. **Allowed only when unborrowed:** `Check.zig` tracks loans on every `var` slot (both `copy` and `unique`).
   At any mutation (`x = ...`, `x += ...`, `x.f = ...`, `x[i] += ...`), **no shared borrow overlapping the
   mutated place may be live after the store**.
4. **Zero keyword breakage:** `var` is unused as an identifier across the entire `lib/` tree.

---

## 2. Ground rules preserved

Every invariant from Gig's memory-safety and concurrency model remains intact:

- **G1. Shared references are truly immutable.** While any `&T` or `[]T` derived from `x` is live, `x` (or the
  borrowed field of `x`) cannot be mutated or dropped. Readers never observe a changing pointee.
- **G2. Signatures tell the whole story.** Because parameters are immutable and `&T` is read-only, a function
  call `f(&x)` or `f(x)` can **never** mutate `x`.
- **G3. Zero ambient mutable state.** Top-level and container `var` declarations remain illegal.
- **G4. Mandatory initialization.** `var x: T;` without `= init` is a compile error; `undefined` remains
  restricted to `unsafe` blocks (`gig_undef`).
- **G5. Explicit ownership.** Moving an owned (`unique`) value still requires `move` (except bare return/break
  identifiers as today). Overwriting a live `unique` variable runs its destructor (or fails at compile time if
  `must_consume`).
- **G6. Structured concurrency stays race-free.** A spawned task borrowing `&x` keeps its loan live until the
  enclosing `scope` drains (`gig_scope_end`), statically blocking every mutation of `x` for the duration of the
  `scope`.

---

## 3. Surface syntax

### 3.1 Declarations

```gig
var sum: u64 = 0;
var carry = @as(u64, 0);
comptime var i: usize = 0;

// Mixed destructuring declaration and reassignment:
var rng = std.Random.DefaultPrng.init(seed);
var a: u32, const tag = nextPair(&rng);
rng, a = stepRng(move rng, a);
```

### 3.2 Assignment and compound assignment statements

All assignments remain **statements** (yielding `void`, never expressions):

| Category | Operators | Notes |
|---|---|---|
| Assignment | `=` | Evaluates RHS before writing LHS (rule `B3`) |
| Wrapping / checked / saturating add & sub | `+=`, `+%=`, `+\|=`, `-=`, `-%=`, `-\|=` | Preserves explicit overflow semantics |
| Multiply, divide, remainder | `*=`, `*%=`, `*\|=`, `/=`, `%=` | Same overflow/zero checks as binary forms |
| Bitwise & shifts | `<<=`, `<<\|=`, `>>=`, `&=`, `^=`, `\|=` | RHS shift amount typed via `typeof_log2_int_type` |
| Destructuring assignment | `lhs0, lhs1 = rhs;` | Mixes existing `var` lvalues, `_`, and new `const`/`var` decls |

Valid safe lvalue forms (`lhs`):

- `x` — a local `var` identifier in the current function (not across a closure/namespace boundary);
- `x.field` — field projection of a valid `var` lvalue (subject to container invariant rules `I1–I4`);
- `x[idx]` — array or vector element of a valid `var` lvalue (`x` has type `[N]T` or `@Vector(N, T)`, bounds-checked).

Dereferencing a raw pointer (`raw_ptr.* = v`, `raw_ptr[i] += 1`) continues to require `unsafe`. Dereferencing a
safe pointer (`ptr.* = v` where `ptr: &T` or `s[i] = v` where `s: []T`) remains a compile error (`"cannot assign
to constant"`).

### 3.3 `while` continue step

With local `var` and `+=` restored, Zig's `while` continue clause (`while (cond) : (step) body`, currently gated
off by `.while_continue_expr_removed` at `src/frontend/Parse.zig:2715`) is re-enabled for `void` step statements:

```gig
var i: usize = 0;
while (i < items.len) : (i += 1) {
    if (shouldSkip(items[i])) continue; // executes `i += 1` before repeating
    process(items[i]);
}
```

---

## 4. Exact semantic and safety specification

### 4.1 Lexical and declaration rules (`V1–V6`)

- **V1. Local-only.** `Parse.parseGlobalVarDecl` rejects `keyword_var` with a targeted diagnostic
  (`"global mutable variables are not permitted in Gig; use 'const'"`). Function parameters, struct/union
  fields, and `|x|` captures in `if`/`while`/`for`/`switch`/`catch` remain immutable (`|*x|` stays disallowed or
  produces `&T` read-only borrows; element mutation uses `arr[i] = ...`).
- **V2. Always initialized.** `var x: T;` without `= expr` is rejected (`AstGen.zig:3539`). `var x: T = undefined;`
  emits `gig_undef` and requires `unsafe`.
- **V3. `&x` is always `&T`.** Applying `&` to a `var` (or any projection `&x.f`, `&x[i]`, `x[a..b]`, or method
  receiver auto-borrow `x.method()`) produces a `const` shared pointer/slice (`&T` / `[]T`). Mutable `*T` slot
  pointers exist solely inside `AstGen`/`Sema` for direct `lvalExpr` store targets and cannot be bound, passed,
  or returned.
- **V4. Unused and unmutated diagnostics.** Existing `AstGen.checkUsed` (`src/frontend/AstGen.zig:3453–3467`)
  already enforces both `"unused local variable"` and `"local variable is never mutated; consider using 'const'"`
  whenever `!local_ptr.used_as_lvalue`. Existing `detectLocalShadowing` (`AstGen.zig:3531`) continues to forbid
  shadowing.
- **V5. No cross-namespace capture.** `AstGen.localVarRef` (`src/frontend/AstGen.zig:8684–8689`) already rejects
  accessing a runtime `LocalPtr` across an inner `struct`/`union` namespace boundary (`"mutable 'x' not
  accessible from here"`).
- **V6. No mutation after an active `defer` / `errdefer` capture.** In Zig, referencing a `var` inside `defer`
  silently reads the stack slot at scope exit rather than the value at the `defer` statement—a common bug when
  refactoring `const` to `var`. If an active user `defer` or `errdefer` scope (`!defer_scope.is_drop`) has
  referenced `var x` (by value load or `&x`), any later mutation of `x` within the extent of that `defer` is a
  compile error, with a note suggesting `const snap = x; defer use(snap);`.

### 4.2 Exclusivity, borrows, and concurrency (`B1–B5`)

- **B1. Every `var` slot is a tracked borrow place.** Today `Check.zig:2383` only inserts `affine` `.alloc`
  slots into `state.places`, so `isTrackedPlace` (`Check.zig:1666`) is `false` for `copy` locals and `&arr`
  records no `PlaceId` in `orig.loans`. Under Proposal 2, every runtime `.alloc` backing a `var` is registered
  in `c.var_slot_ptrs`, and `isTrackedPlace` returns `true` for `var` slots (and their `fieldPlace` children)
  regardless of whether the type is `copy` or `unique`.
- **B2. No live overlapping borrow across a mutation.** Every `.store` / `.store_safe` targeting a `var` slot
  (or projection thereof) invokes `checkNoLiveBorrow(state, mutated_place, inst, null, "mutate")`:
  - **Whole-variable or array-element write (`x = v`, `arr[i] += 1`):** `mutated_place` is `slot_root` (or the
    array field's `fieldPlace`). Any borrow of `x` or any field/element of `x` live *after* the store fails
    compilation.
  - **Struct field write (`pair.b += 1`):** `mutated_place` is `fieldPlace(slot_root, b)`. Because
    `placesOverlap` (`Check.zig:1652`) checks ancestor/descendant overlap, a live borrow `&pair.a` of a
    **disjoint sibling field** does **not** overlap `pair.b` and is allowed, whereas a live `&pair` or `&pair.b`
    is rejected:
    ```gig
    var pair: struct { a: [4]u8, b: usize } = .{ .a = "ping".*, .b = 0 };
    const name: []u8 = &pair.a;
    pair.b += name.len; // OK: `name` borrows `pair.a`, disjoint from `pair.b`
    pair.a[0] = 'P';    // ERROR: cannot mutate `pair.a` while `name` is still active
    _ = name[0];
    ```
  - **Short-lived borrows:** Because `Check.zig` uses backward CFG liveness (`live_after_normal` /
    `live_after_drop`), any borrow whose last read precedes the store (`inspect(&x); x += 1;`) is already dead
    at the store and succeeds, and codegen can reuse stack storage cleanly.
- **B3. RHS-before-store evaluation (no in-place RLS clobbering).** In `AstGen.assign` (`AstGen.zig:3721–3725`),
  Zig passes `.rl = .{ .ptr = lvalue }` directly into `rhs`, causing in-place aliasing bugs such as
  `p = .{ .x = p.y, .y = p.x }` clobbering `p.x` before reading `p.x`. For reassignments to an existing `var`,
  `AstGen` evaluates `rhs` to an SSA/temporary value first (using `.rl = .{ .ty = typeof(lvalue) }` for type
  inference) and then emits the store:
  1. `p = .{ .x = p.y, .y = p.x };` and `x = next(&x);` evaluate `rhs` against the untouched old `x`;
  2. Any temporary borrow `&x` inside `rhs` dies before the store instruction runs, satisfying `B2`;
  3. If `rhs` exits early via `try`, `break`, or `return`, `x` retains its prior intact value (and drop state).
- **B4. Concurrency (`scope` and `spawn`).** No new concurrency rule is needed once `B1` and `B2` are active:
  - If `var x` is declared **inside** `scope(io)` and `&x` is passed to `spawn`: `Check.zig:2787`
    (`d >= scope_depth`) already rejects it because `x` does not outlive the `scope`.
  - If `var x` is declared **outside** `scope(io)` and `&x` is passed to `spawn`: `Check.zig:1132–1136`
    (`scope_spawns` at `gig_scope_end`) marks all spawned borrow holders live until `gig_scope_end`. Rule `B2`
    therefore rejects **every** mutation of `x` anywhere inside the `scope` after `spawn`, while allowing
    multiple tasks to read `&x` concurrently and allowing `x` to be mutated again once `scope(io)` drains:
    ```gig
    var table = buildTable();
    table[0] += 1; // OK: before `scope`
    const sum = scope(io) blk: {
        const t1 = spawn worker(&table, 0, io);
        const t2 = spawn worker(&table, 1, io);
        // table[0] += 1; // ERROR: `table` has an active borrow held until `scope` drains
        break :blk (join t1) + (join t2);
    };
    table[0] += sum; // OK: `scope` has drained; borrow is dead
    ```
- **B5. Borrow-carrying `var`s (`[]T`, `&T`, structs with borrows) and regions.** On every store into a `var`
  slot, `Check.zig:2445–2453` **already** runs `checkOriginValidAt` against `slot_env[slot_root]` (recording the
  lexical depth, `active_regions`, and `active_scopes` where the `var` was declared) and merges `val_origin`
  into `state.slot_origins[slot_root]`. Consequently:
  - Assigning a slice/reference from an inner `region r` or inner block stack local into an outer `var s: []u8`
    is rejected (`"borrowed value escapes lexical region"` / `"reference to local stack allocation escapes"`).
  - Returning `s` from a function checks the merged `slot_origins[s]` against the function's `region(...)`
    contract and rejects local stack loans.

### 4.3 Ownership and destructor rules for `unique` `var`s (`O1–O5`)

- **O1. Compound operators (`+=`, etc.) apply only to numeric/vector/pointer-offset types**, which are `copy`.
  `unique` values use `=` (and `move`).
- **O2. Reassigning a `unique` `var` drops any still-owned previous value.** After `rhs` is evaluated (and any
  `move x` inside `rhs` has run), `AstGen`/`Sema` emits a pre-store `gig_drop` on the destination lvalue before
  emitting `.store`:
  - **Move-and-update (`buf = try buf.append(b)`):** `move` (or consuming method receiver) marks `buf` `.moved`
    while evaluating `rhs`. If `append` fails via `try`, `buf` was already consumed by `append` and is not
    dropped twice; if `append` succeeds, the pre-store `gig_drop` sees `place_state == .moved` and is erased at
    compile time (`Check.zig:2621`), and `.store` marks `buf` `.initialized` again (`Check.zig:2496–2497`).
  - **Overwrite without move (`buf = Buf.init(alloc)`):** `buf` is still `.initialized` after `rhs` evaluates.
    The pre-store `gig_drop` checks `checkNoLiveBorrow`, rejects `must_consume` types (`Check.zig:2649`:
    linear values cannot be silently overwritten!), and destroys the old `Buf` before storing the new one.
  - **Overwrite after conditional move:** If `buf` is `.maybe_moved`, the pre-store `gig_drop` lowers to
    `Air.GigDrop.conditional` (`Check.zig:2635–2642`), which destroys the old value iff the runtime moved-flag
    is `false` and resets the flag (`Lower.zig:408–410`).
- **O3. Runtime drop-flag reset on `.store`.** Today `Check.Flags` (`Check.zig:523–535`, `Lower.zig:340–346`)
  only sets `flag = true` at `gig_move` sites because places were never re-initialized after a `gig_move`. With
  `var`, a place guarded by a runtime drop flag may be moved (`flag = true`) and later reassigned a new live
  value on a path where the pre-store `gig_drop` was statically `.moved` (and therefore erased). `Check.Flags`
  adds `stores: AutoHashMapUnmanaged(Air.Inst.Index, ArrayListUnmanaged(u32))` so `Lower.zig` emits
  `flag = false` alongside any `.store` that re-initializes a flagged place (or enclosing flagged parent). The
  invariant `flag == (place is currently moved out)` then holds across arbitrary branches and loops.
- **O4. Partial moves.** If a `unique` field `s.f` of a plain struct `var s` (without whole-struct `deinit`) is
  moved out (`consume(move s.f)`), `s` is marked `parted` (`Check.zig:1621`):
  - Reading or moving whole `s` is rejected until `s.f = new_f` re-initializes `s.f` (or whole `s = new_s`
    drops any remaining live sibling fields and redefines `s`).
  - Re-initializing `s.f = new_f` sets `s.f` back to `.initialized`; when no child of `s` remains `.moved` /
    `.maybe_moved` / `dropped`, `s` clears `parted`. (In the initial implementation stage, moving an individual
    field out of a `var` struct can simply require re-initializing the whole struct or keeping `const`
    destructuring for partial moves, relaxing to per-field restoration as an optional refinement.)
- **O5. `tail return` interaction.** Existing `genTailDrops` (`AstGen.zig:1357`) and `Check.zig:2652` already
  reject `tail return` if any local `unique` binding in scope is still `.initialized` or `.maybe_moved` (because
  its `deinit` would have to run after the tail call). Moving `move x` into the `tail return` call leaves `x`
  `.moved` and succeeds.

### 4.4 Loops (`for`, `while`, labeled `switch`) under Boundary B (`L1–L4`)

- **L1. Plain `copy` `var`s (no borrows, not `unique`):** Freely mutated inside `for`, `while`, and `if`/`switch`
  branches whenever `B2` (no live borrow) holds. Covers counters, accumulators, limb arrays, carry flags, PRNG
  states, and state machines.
- **L2. `unique` `var`s across loop back-edges:**
  - If an outer `unique` `var` is moved inside a loop (`consume(move u)`), and any path reaches `.repeat`
    (`continue` or end of loop body) with `u` in `.moved` or `.maybe_moved` state, the next pass of
    `Check.zig`'s loop checker sees `isMoved(u)` at the use/move site inside the loop (or at scope-exit drop if
    `.maybe_moved` with `must_consume`) and rejects `"use of moved unique value"`!
  - Conversely, if every path reaching `.repeat` reassigns `u` (`u = try step(move u)`), `u` returns to
    `.initialized` at `.repeat` (while any `try` exit unwinds cleanly via `O3`'s runtime drop flag).
- **L3. Fixed-point loop checking for borrow-carrying `var`s (`var rest: []T = ...`):**
  - Today `Check.zig:3575–3596` runs `.loop` twice, whereas `.loop_switch_br` and backward liveness
    (`Check.zig:993–1006`) already run to a fixed point, and `PathState.mergeChanged` (`Check.zig:436`) already
    computes whether any `PlaceState` or `Origin` grew!
  - Upgrading `.loop` in `Check.zig:3575` to iterate `while (repeat_state merged changes)` (typically 1–2
    iterations; bounded by the finite height of `PlaceState` $\times$ finite `Origin` bitsets) **and** checking
    `active_regions_at_entry` at `.repeat` (matching `.switch_dispatch` at `Check.zig:3552–3559`) makes
    slice-shrinking and cursor loops (`var rest = input; while (rest.len > 0) rest = rest[1..];`) 100% sound
    even when multiple borrow variables exchange origins across iterations.
- **L4. Loans across loop back-edges.** `analyzeLivenessBackward` (`Check.zig:981–1007`) **already** computes
  the backward fixed point `loop_head_normal` / `loop_head_drop` and saves it at `.repeat`. Therefore, if a
  borrow created in iteration $k$ can be read in iteration $k + 1$ (by being stored into an outer `var p = &x`),
  `p` is live across `.repeat` and `B2` automatically rejects mutating `x` inside the loop!

### 4.5 Container and slice representation invariants (`I1–I4`)

Allowing `x.field = v` and `x[i] = v` requires closing four representation traps that did not exist when all
locals were `const`:

- **I1. Slice `.len` and `.ptr` fields require `unsafe` to mutate.** In `Sema.zig:27199–27219`, projecting
  `.len` or `.ptr` on a non-const `*[]T` produces mutable `.ptr_slice_len_ptr` (`*usize`) and
  `.ptr_slice_ptr_ptr`. Writing `s.len = 999999;` in safe code would bypass bounds checks. Reading `s.len`
  remains safe; taking a mutable lvalue to `s.len` or `s.ptr` requires `unsafe` (safe code slices via
  `s = s[a..b]`).
- **I2. External structs/unions with raw pointers or `unsafe_init`.** `Sema.girGigUniqueUpdate`
  (`src/Sema.zig:36707–36716`) and `gigRequireSafeContainerInit` (`36954–36985`) already forbid safe code
  outside a type's defining file from rebuilding a struct marked `pub const unsafe_init = true` or containing
  raw pointers (`containsRawPtr`, such as `std.ArrayList(T)` or `OwnedSlice(T)`), because mutating `.len` or
  `.capacity` independently of the raw pointer breaks memory safety. Mutable field projection (`x.field` as an
  lvalue) must enforce the **exact same module-boundary rule**: outside `unsafe` and outside the defining file,
  fields of a `containsRawPtr` or `unsafe_init` container are read-only (`*const Field`).
- **I3. Structs with custom `deinit`.** Outside the defining file (or when `field` is `unique`), individual
  fields of a struct that declares `pub fn deinit(self: unique Self) void` cannot be moved out or overwritten
  behind `deinit`'s back; mutation goes through the type's methods (`list = try list.append(x)`) or whole-value
  replacement (`list = new_list`, which runs `deinit` on the old value).
- **I4. Tagged unions and optionals.** Whole-variable reassignment (`u = .{ .other = v };`, `opt = null;`)
  checks `B2` on the whole `var` (rejecting the write if a borrow of the previous payload is still live!) and
  drops any live `unique` payload via `O2`. Direct mutation of an active union field (`u.active = v`) requires
  the runtime safety tag check (`.union_field_ptr` safety check already in `Sema`) plus `B2` on `u`.

---

## 5. Compiler implementation plan (staged)

Almost all GIR, Sema, and AIR machinery for `var` and `op=` is **still present** from Zig (`AstGen.assignOp` at
`AstGen.zig:4011–4111`, `Gir.Inst.Tag.alloc_mut` / `.alloc_inferred_mut` / `.inplace_arith_result_ty`,
`Sema.girAllocMut` at `Sema.zig:3938`, `Sema.girAllocInferred(false)` at `3964`, `Sema.storePtr2` at `30716`,
and `Scope.LocalPtr.used_as_lvalue` at `AstGen.zig:3462`).

### Stage 1: Frontend restoration + `&x` const-reference lock (`tokenizer`, `Ast`, `Parse`, `AstGen`, `Sema`)

1. **`src/frontend/tokenizer.zig`:** Restore `.keyword_var` (`"var"`) and compound assignment tokens
   (`.plus_equal`, `.plus_percent_equal`, `.plus_pipe_equal`, `.minus_equal`, `.minus_percent_equal`,
   `.minus_pipe_equal`, `.asterisk_equal`, `.asterisk_percent_equal`, `.asterisk_pipe_equal`, `.slash_equal`,
   `.percent_equal`, `.angle_bracket_angle_bracket_left_equal`,
   `.angle_bracket_angle_bracket_left_pipe_equal`, `.angle_bracket_angle_bracket_right_equal`,
   `.ampersand_equal`, `.caret_equal`, `.pipe_equal`).
2. **`src/frontend/Ast.zig` & `Parse.zig` & `AstRlAnnotate.zig`:**
   - Restore `.assign_*` node tags and `Parse.assignOpNode` (`Parse.zig:1450`).
   - Accept `.keyword_var` alongside `.keyword_const` in local `parseVarDeclProto` (`Parse.zig:825`), while
     explicitly rejecting `.keyword_var` in `parseGlobalVarDecl` (`Parse.zig:892`) with a clear Gig diagnostic.
   - Re-enable `parseWhileContinueExpr` (`Parse.zig:2715`) for `while (cond) : (step_assign_expr)`.
3. **`src/frontend/AstGen.zig`:**
   - Restore the `.keyword_var` arm in `varDecl` (`AstGen.zig:3561`) and `assignDestructureMaybeDecls`
     (`AstGen.zig:3838, 3967`), emitting `.alloc_mut` / `.alloc_inferred_mut` / `.alloc_comptime_mut` and
     wrapping runtime `var`s that may hold `unique` values in `emitGigDropDefer(..., is_ptr = true)`.
   - **Critical fix #1 (`V3` — `&x` is always `&T`):** In `.address_of` (`AstGen.zig:872–886`), change default
     `operand_rl` from `.ref` to `.ref_const`, and in `localVarRef` (`AstGen.zig:8698–8710`), when
     `ri.rl == .ref_const` (or `.ref_coerced_ty`, since all safe pointer types in Gig are `const`), wrap a
     mutable `local_ptr.ptr` with `.make_ptr_const` and **do not** set `used_as_lvalue = true`. Only `lvalExpr`
     requests `.rl = .ref` and sets `used_as_lvalue = true`.
   - **Critical fix #2 (`B3` — RHS before store):** Update `assign` (`AstGen.zig:3721–3725`) so assignments to
     local `var` lvalues evaluate `rhs` first and emit `.store_node` (preceded by pre-store `.gig_drop` when
     potentially `unique`), rather than passing `lvalue` as `.rl = .{ .ptr = ... }` into `rhs`.
   - Enforce `V6` (reject mutating `x` when an enclosing user `Scope.Defer` referenced `x`).
4. **`src/Sema.zig`:**
   - Enforce `I1` (mutable `.ptr_slice_len_ptr` / `.ptr_slice_ptr_ptr` requires `unsafe`, `Sema.zig:27199`) and
     `I2`/`I3` (mutable struct/union field pointer outside `unsafe` / defining file rejected when container has
     `unsafe_init`, `containsRawPtr`, or custom `deinit`, `Sema.zig:27298`).
   - Record runtime `var` `.alloc` instructions in a `sema.gig_var_allocs` set (including resolved
     `inferred_alloc`s at `Sema.zig:4041`) so `Check.zig` distinguishes mutable `var` slots from immutable
     `const` spills.

### Stage 2: Exclusivity, loop fixed-point, and `unique` reassignment in `Check.zig` & `Lower.zig`

1. **`src/Gig/Check.zig`:**
   - **Tracked `var` places (`B1`):** At `.alloc` (`Check.zig:2364`), if `c.sema.gig_var_allocs.contains(inst)`,
     insert `inst` into `c.var_slot_ptrs` and have `isTrackedPlace` (`Check.zig:1666`) return `true` for
     `var_slot_ptrs` and their `fieldPlace` descendants, so `.ptr_cast`, `.struct_field_ptr*`, `.slice`, and
     `.ptr_elem_ptr` (`Check.zig:2923, 3040, 3081`) populate `orig.loans` for `copy` and `unique` `var`s alike.
   - **Exclusive store check (`B2`):** At `.store` / `.store_safe` (`Check.zig:2404`), if the destination is an
     already-initialized `var` slot (i.e. subsequent stores after the initial declaration store), determine
     `mutated_place = c.ptr_place.get(dst_idx) orelse slot_root` and call
     `checkNoLiveBorrow(state, mutated_place, inst, null, "mutate")`.
   - **Loop fixed-point (`L3`):** In `.loop` (`Check.zig:3575–3596`), record `active_regions_at_entry` (checking
     it at `.repeat` alongside `active_scopes_at_entry`) and loop `checkBody` while `mergeChanged` reports a
     new `PlaceState` or `Origin` growth.
   - **Drop-flag reset tracking (`O3`):** Record stores into `var` places in `consumers`/`reinitializers` so
     that after `flag_of_place` is finalized, any `.store` into a flagged place (or parent of a flagged place)
     is added to `Flags.stores`.
2. **`src/Gig/Lower.zig`:**
   - When lowering `.store` / `.store_safe`, if `l.flags.stores.get(inst)` is non-empty, emit
     `store(flag_alloc, .bool_false)` alongside the store (mirroring `l.flags.moves` at `Lower.zig:340–356`).

---

## 6. Relationship to Proposal 1 (`1-simpler-language-revised-fable5.2.md`)

Adopting Boundary B substantially shrinks Proposal 1's surface area and staging risk:

| Proposal 1 item | Impact of Proposal 2 (`var` + `op=`) |
|---|---|
| **F3 (`for` fold `: (acc = init)`), F4 (`=>` scan), F5 (`while : (state)`), Stage 2a/2b** | **Superseded / no longer needed.** Standard `var acc = ...; for (xs) \|x\| ...` and `while (cond) : (i += 1)` express single folds, multi-variable state, carry scans, early `continue`, and slice-shrinking loops without `: (...)` state tuples, `=>` headers, or custom loop-slot markers. |
| **Stage 0 / F13 (`Scratch` removal in `lib/std/mem.gig`)** | **Solved immediately for `copy` types.** `arrayGenerate`, `arrayGenerateCtx`, `arrayWith`, and `arrayFromSlice` can be written with `var out: [N]T = @splat(...); for (0..N) \|i\| out[i] = ...;` in 100% safe, `comptime`-compatible Gig. |
| **F1 (array-producing `for`) & F2 (`..x`, `..@splat(0)`)** | **Still valuable and orthogonal.** Essential for `[N]unique T` (where `@splat` dummy initialization is impossible) and concise expression-level limb arithmetic (`for (a, b) \|x, y\| x + y`). |
| **F6 (tuple/array `join`)** | **Orthogonal — keep.** Concurrent fan-out still benefits from `try join .{ spawn a(), spawn b() }`. |
| **F7 (`with` pre-move update order)** | **Keep (lower urgency).** Still cleaner for functional updates on `const`/`unique` expressions (`return with(move self, .{ .n = self.n + 1 })`), though `var` also eliminates pre-`move` temporaries locally. |
| **F8 (`unsafe(expr)`), F9 (`(A, B)`), F10 (`frozen` auto-borrow)** | **Orthogonal — keep.** |
| **F11 (`wipe_on_drop`)** | **Compatible, with one rule (`W4`):** If a `wipe_on_drop` value lives in a `var` and is overwritten by `s = new_s`, either the pre-store drop wipes before writing or the store overwrites the exact same stack slot in place; moving out of `s` still carries F11's stated copy caveat (`W3`). |

---

## 7. Before and after examples

### 7.1 Straight-line builders, hashers, and PRNGs (not solved by Proposal 1)

```gig
pub fn buildPacket(alloc: std.mem.Allocator, rng_seed: u64, payload: []u8) !unique std.ArrayList(u8) {
    var rng = std.Random.DefaultPrng.init(rng_seed);
    rng, const nonce = std.Random.int(move rng, u32);

    var h = std.hash.Wyhash.init(nonce);
    h = h.update(payload);

    const digest = h.final();
    var out = std.ArrayList(u8).init(alloc);
    out = try out.appendSlice(std.mem.asBytes(&nonce));
    out = try out.appendSlice(payload);
    out = try out.appendSlice(std.mem.asBytes(&digest));
    return out; // implicit move of owned local on return, as for `const`
}
```

### 7.2 Carry-scan and multi-limb arithmetic (`decaf448`)

```gig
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
```

### 7.3 Cancelable scalar multiplication (`decaf448`, without hoisted helpers or `: (acc)` syntax)

```gig
pub fn scalarMulIo(self: Element, scalar: Scalar, io: std.Io) std.Io.Cancelable!Element {
    try io.checkCancel();
    var acc: Element = .identity;
    for (0..446) |step| {
        const bit_idx: u9 = @intCast(445 - step);
        if ((bit_idx & 63) == 63) try io.yield();
        const dbl = acc.dbl();
        acc = dbl.ctSelect(dbl.add(self), scalar.bit(bit_idx));
    }
    return acc;
}
```

### 7.4 Safe, `comptime`-capable `arrayWith` in `lib/std/mem.gig` (zero `unsafe`, zero `Scratch`)

```gig
pub fn arrayWith(comptime T: type, comptime N: usize, a: [N]T, idx: usize, val: T) [N]T {
    var out = a;
    out[idx] = val;
    return out;
}
```

### 7.5 Shrinking-slice parser loop (rejected by Proposal 1 rule `S1`, safe in Boundary B)

```gig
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

## 8. Required test matrix

| Area | Must be rejected at compile time | Must compile and run (incl. `comptime` & `-ofmt=c`) |
|---|---|---|
| **Declarations & types (`V1–V5`)** | top-level `var x = 1;`; `fn f(var x: u32)`; uninitialized `var x: u32;`; safe `var x: u32 = undefined;`; unmutated `var x = 1;`; `var` shadowing; closure/inner-struct access to outer `var`; assigning `p.* = 1` where `p = &x` (`&x` is `&T`) | `var` with explicit and inferred types; `comptime var` loops; destructuring `var a, const b = ...` and `a, b = ...`; `while (c) : (i += 1)` with `continue` |
| **Exclusivity & borrows (`B1–B3`)** | `const p = &x; x += 1; _ = p.*;`; `const s: []u32 = &arr; arr[0] = 9; _ = s[0];`; `const p = &u.payload; u = .other; _ = p.*;`; loop storing `&x` into outer `var p` and mutating `x` on next iteration | `inspect(&x); x += 1;` (dead borrow); `x = transform(&x);` and `pair = .{ .a = pair.b, .b = pair.a };` (RHS before store); mutating `pair.b` while `&pair.a` is live |
| **Regions & escapes (`B5`, `L3`)** | outer `var s: []u8` assigned borrow from inner `region r` or inner block local; returning outer `var s` after storing local `&arr`; multi-hop borrow rotation escaping a region in a `while` loop | `var rest = slice; while (...) rest = rest[1..]; return rest;` preserving parameter `region` summary |
| **Concurrency (`B4`, `B5`)** | `scope(io)` spawning `worker(&x)` followed by `x += 1` before scope exit; `var x` inside `scope(io)` borrowed by `spawn`; outer `var t` assigned `spawn` handle from inner `scope` | mutating `var x` before `scope(io)`, reading `&x` across multiple `spawn` tasks, and mutating `x` again after `scope(io)` drains |
| **Ownership & drops (`O1–O5`)** | overwriting `must_consume` `var` without `move`; moving `unique` `var` in one `while` branch without reassigning before back-edge; `tail return` while `unique` `var` is still live; mutating `x` after `defer use(&x)` (`V6`) | `buf = try buf.append(x)` in straight-line and `while` loops (verified 0 leaks / 0 double-frees on both `Ok` and `Err` paths); overwriting `unique` `var` without `move` drops old value exactly once; conditional move + conditional reassignment resets drop flag (`O3`) |
| **Container invariants (`I1–I3`)** | `slice.len = 10` and `slice.ptr = ...` outside `unsafe`; `array_list.len = 99` outside `std.ArrayList`'s file; mutating fields of `unsafe_init` types | `slice.len` reads; in-module field updates inside container implementations; plain struct/array nested mutations `state.grid[r][c] ^= mask` |
