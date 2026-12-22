# Local `var` with one door for writes: plan v8

| | |
|---|---|
| Revises | [2-local-var-revised3-carbon4max.md](2-local-var-revised3-carbon4max.md) (v7, Gemini 4 Carbon) and [2-local-var-revised3-fable5.2.md](2-local-var-revised3-fable5.2.md) (v6) |
| Reviews | [2-local-var-review-fable5.2.md](2-local-var-review-fable5.2.md) (M1–M6, O1–O3, C1, C2, E1, E2), [2-local-var-review-carbon4max.md](2-local-var-review-carbon4max.md) (R-G1 to R-G5), [2-local-var-review2-fable5.2.md](2-local-var-review2-fable5.2.md) (N1 to N4), [2-local-var-review2-carbon4max.md](2-local-var-review2-carbon4max.md) (V4-G1 to V4-G5), [2-local-var-review3-fable5.2.md](2-local-var-review3-fable5.2.md) (S1, D1, D2), [2-local-var-review3-carbon4max.md](2-local-var-review3-carbon4max.md) (V6-G1 to V6-G5), [2-local-var-review4-fable5.2.md](2-local-var-review4-fable5.2.md) (T1 to T5) |
| Earlier plans | [v1](2-local-var-initial-carbon4max.md), [v2](2-local-var-revised-fable5.2.md), [v3](2-local-var-revised-carbon4max.md), [v4](2-local-var-revised2-fable5.2.md), [v5](2-local-var-revised2-carbon4max.md) |
| Author | Claude Fable 5.2 |
| Date | 2026-12-18 |
| Compiler state | `136dadbd`, the commit that renames ZIR to GIR. It changes names only: the line numbers cited are also those of `c79effb9`. |
| Evidence | Reading of the sources only. Nothing was compiled or run. Section 12 lists what is assumed. |

> **Implementation Status (`src/`):** Fully implemented (including [`review5`](2-local-var-review5-fable5.2.md) items). Exact compiler behavior where `src/` refines or extends this plan:
> - **Section 9 coexistence:** Proposal 1's `F3` fold (`Stages 1, 2a, 2b`) and `F2` `..@splat(v)` were **retained** alongside `var`, `while (cond) : (step)`, and `**`.
> - **Place steps (`P2`, `P4`):** `comptime`-known `[i]` indexing is also accepted on tuple `var`s; inside `unsafe`, mutable raw-pointer `var`s (`*raw T`, `[*]raw T`, `[]raw T`) also project directly via `.field`/`[i]`. Plain non-affine scalar fields of a same-file/raw-free `var b: unique Box` may be assigned directly (`P4` checks whether the assigned sub-place is affine, while `P3` guards raw-pointer invariants).
> - **Raw door (`U1`) & variadics (`W3`):** `@ptrCast(&place)` also implies `const_cast` for optional mutable raw pointer targets (`?*raw U`, `?[*]raw U`, `?[]raw U`). `@cVaStart()` is permitted in safe variadic functions (`var ap = @cVaStart();`), while `@cVaArg`, `@cVaCopy`, and `@cVaEnd` require `unsafe`.
> - **`.wipe_on_drop` (`W5`) & temporaries (`review5` `F5`, `N2`):** `var` slots of `.wipe_on_drop` types are wiped before overwrite and on scope exit (unnamed rvalue temporaries without a pointer-backed slot are not wiped); borrowing an unbound owned temporary and `unique` on scalars/vectors are rejected. See [gig-migration.md](../gig-migration.md) and [zig-keywords.md](../zig-keywords.md#11b-var).

This is a complete specification; it does not need the earlier plans beside it. The surface is that of v1:
`var` for locals, `=`, the compound operators, the `while` continue step, and `&x` read-only. The
architecture is that of v2 to v7. Section 2 lists what differs from v7 and from v6, and why.

## 1. Design rules

- **R1. One door for writes.** In safe code the storage of a variable is written by the commit step of an
  assignment (R2) and by nothing else. Safe code has no other way to write through a pointer: a mutable
  pointer that is not raw is the compiler's type for a slot and never the type of an expression, and every
  operation that writes through a pointer operand requires `unsafe` (W1–W3). Every other mention of a
  variable is a *use by name*. A use by name is handled as a mention of a constant is handled today, with
  one difference: no pointer to a variable is exempt from the loan check (X2). `unsafe` code has a second
  door, a raw pointer (U1). The checker does not follow what goes through it; the author answers for it
  (U3).
- **R2. Evaluate, then commit.** An assignment first evaluates everything it needs, to values. Then it
  writes. No user expression runs between the moment a place is located and the moment it is written. The
  variable's storage is never where the new value is built.
- **R3. Every pointer to a variable names the variable and carries a loan.** What is true of the variable
  (moved, missing a part) is true of every access through the pointer, and an assignment sees every pointer
  that may still be used. This includes a pointer to the payload of an optional or of an error union that
  the variable holds.
- **R4. The checker changes the program only after it has converged, and it fails closed.** Loop analysis
  runs to a fixed point. If it cannot finish, that is a compile error.
- **R5. Tasks see no mutable storage** (stage A). What a task can borrow is what it can borrow today.
- **R6. Owned values are replaced whole** (stage A). A part of a variable can be assigned only if the part
  is plain data.
- **R7. One mechanism per rule.** Where the compiler already decides a question (who may build a struct,
  how deep a block is, what a binding pointer means, when a place is new), this plan uses that mechanism
  and repairs it at its source. It does not add a second one beside it.
- **R8. No name of the old value survives an assignment.** What still refers to the value that a place
  held is either a pointer to it (a loan, R3) or a copy of an owned value (a *second name*, X3c). An
  assignment is rejected while either may still be used. Everything that names the place is checked as
  the one or as the other (I2).

What stays true from today's Gig: a shared reference never sees its target change (G1); a call cannot
change the storage of its arguments (G2); there is no mutable state outside function bodies (G3); every
variable is initialized (G4); an owned value is destroyed exactly once, or consumed on every path when it
is `must_consume` (G5); tasks are free of data races (G6).

## 2. What differs from v7 and from v6

| Rule in v7 (and in v6) | Here | Reason ([fourth review](2-local-var-review4-fable5.2.md)) |
|---|---|---|
| X3c leaves out the slot and the pointers into it that are not binding pointers (v6: "the pointers into it") | the same set, as invariant I2: X3c leaves out exactly what X3a checks | 2.1: v6's sentence could be read as "every entry of `local_slot_root`", which lets a spilled copy through |
| Links: `placeOf` at four sites (v6: at payload pointers) | every link is made with `placeOf`, and I1b asserts it where a link is written | 2.2: a later projection of a field is not the id of a place |
| I1: the place of a move is in `state.places` (v6: a moving load has a link) | I1a and I1b | T2: the load enters whatever id it computed into `state.places` |
| Writes: `unsafe` for a lone `@constCast`, and for `@memcpy` and `@memset` on a raw pointer (v6: assumed that every cast requires `unsafe`) | W1–W3: every cast; no mutable pointer that is not raw; every builtin that writes through a pointer | 2.3, T5: safe code writes with `@memset(@constCast(&c), 0)` today |
| U1 is lowered to a pointer made from the slot, recorded in Sema and skipped by the checker | U1 is the cast of the reference `&place` with the `@constCast` implied; the checker has no case for it | 2.4: four defects of the lowering (V6-G4), none of the design |
| V3 is decided in Sema (v6: in AstGen, on any cast) | in AstGen; a commit and `@ptrCast(&place)` count | T4: Sema sees one instantiation and no dead branch |
| Variable slots are found by their allocation instruction: three (v6: two) | by the marker after the initializer | 2.5: `var` with `align` uses a third instruction |
| O2.1 for a stored constant: stage A0 (v6: stage A) | stage A0 | 2.5: `continue :sw` stores a constant today |
| V4: `comptime var` as in Zig | the same surface as a run-time variable | W2 is then true of every expression |
| Tests for V6-G2 on field reads; a loop under "must run" that X3c rejects | the destructuring form; the loop with `move` | T1, T3 |
| Section 12 has 4 items (v6: 13) | 17 items | 1.6: reading is not a run |

Unchanged from v6: R2–R7, V1, V2, P1–P5 with D1, A1–A3 with W5, X1, X3a, X3b, X4–X6, U3, L1–L4, O1, O3–O6,
C1–C3, the four `unsafe_init` markers, and the stages.

## 3. Surface

### 3.1 Declarations

```gig
var sum: u64 = 0;
var carry = @as(u64, 0);
var block: [64]u8 align(16) = @splat(0);
comptime var i: usize = 0;
var a: u32, const tag = nextPair(seed);       // declarations in a destructuring
```

- **V1.** `var` declares a local in a function body, a `test` or a `comptime` block. It is not allowed at
  container level, on a parameter, on a field or on a capture.
- **V2.** An initializer is required. `undefined` requires `unsafe`, as for `const`.
- **V3.** A variable that is never assigned after its declaration is a compile error ("consider using
  'const'"). A commit counts as an assignment, and so does `@ptrCast(&place)` (U1), whatever its result
  type: the check is made on the source, where types are not known. `&x` alone does not count. Unused
  variables and shadowing are errors as for constants. A variable cannot be named from inside a nested
  container declaration. All three checks exist in AstGen today.
- **V4.** `comptime var` has the same surface: it is written by assignment to a place, and `&x` is `&T`.
  Otherwise it behaves as in Zig. The checker of section 5 runs on run-time code; at compile time the
  evaluator checks every access itself.

A deferred statement reads a variable when it runs, not when it is written. This is what makes the rollback
idiom work, and it needs no rule:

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
- **P2.** A `.name` step selects a field of a struct or tuple. A `[i]` step selects an element of an array or
  a vector. Nothing else is a step. So these are not places: `p.*`, a slice element, `s.len` and `s.ptr` of
  a slice, `opt.?`, a field of a union. A slice is shortened with `s = s[a..b]`. A union or an optional is
  assigned as a whole (`u = .{ .other = v }`, `opt = null`). A step does not go through a value of `frozen`
  type: a sealed value is replaced, not edited.
- **P3.** A field assignment adds no power. A field step through a struct is allowed where the long form
  of the assignment is allowed. For an owned value the long form is `x = with(move x, .{ .f = v })`. For a
  plain value it is a literal that copies the other fields. So, for every struct type `S` on the path:
  - **Build**, always: the predicate of struct literals, `gigRequireSafeContainerInit`
    (`Sema.zig:36954-36969`). `unsafe` is required if `S` declares `unsafe_init`, and, outside the file
    that defines `S`, if one of its fields exposes a raw pointer.
  - **Change**, when the value that is stepped through is owned: in addition, what `with` requires
    (`Sema.zig:36707-36716`). Outside the file that defines `S`, `unsafe` is required if `S` contains a
    raw pointer at any depth.

  A tuple has no defining file, and the literal predicate alone applies to it. Both predicates exist
  today and neither is changed: `with` and the assignment call one function for *Change* (decision D1,
  section 10). A type that keeps a relation between its fields says so as it does today, with
  `unsafe_init`, and is then changed through its methods: `list = try list.append(x)`.
- **P4.** Stage A: the type of the location that the last step selects is not owned. The variable itself
  may be owned: `conn.bytes_sent += n` is fine for a `unique Conn`. An owned field is replaced with `with`.
- **P5.** For the exclusivity rule, the place of an assignment is the variable followed by its leading field
  steps. The first element step ends it: an element is not a place, the array is. The place of
  `m.rows[i].x = v` is `m.rows`.

### 3.3 Assignment

```gig
place = expr;
place op= expr;                    // every compound operator of v1, section 3.2
place0, _, const c, var d = expr;  // places, discards and declarations can be mixed
while (cond) : (i += 1) body       // the continue step is an assignment or a block
```

Assignments are statements. The continue step runs after the body and on `continue`, not on `break`.

`for (arr) |x|`, `if (opt) |v|` and `switch (u) |v|` capture a copy. For plain data that is all: the copy
is a value of its own. A copy of an owned value is a second name of that value (X3c); to take the value
out of a variable, write `move`. Pointer captures (`|*e|`) are uses by name (X2).

## 4. What an assignment does

- **A1. Order.**
  1. The index expressions in the places are evaluated left to right, each once, and bounds-checked.
  2. The right-hand side is evaluated to a value. Its result type is the type of the place, which is known
     without evaluating the place. The variable's storage is never the result location.
  3. Commit. For each target, left to right: a declaration is initialized; `_` discards; for a place, when
     it is a whole variable that is owned, what it still owns is destroyed (O1), then the value is stored,
     with one store. If the value of step 2 lived in a temporary of a `wipe_on_drop` type, the temporary
     is wiped (W5).
- **A2.** `p op= e` means `p = p op e`, with the index expressions of `p` evaluated once. The read of `p`
  therefore comes before `e`, and the operator's own checks (overflow, division by zero) are part of
  step 2.
- **A3.** In stage A the commit makes no checks: they are all in steps 1 and 2. The only user code in it is
  the destructor of an old value (O1). It receives that value, has no access to the variable, and in
  stage A always precedes a store to a whole variable, so no pointer into a part exists while it runs.

There is no A4. v4 and v5 allowed the compiler to build the value in the variable under a condition on the
source. Neither condition was sound (V4-G3; third review, 2.3). A sound one would speak about the whole
function: no pointer to the variable is formed anywhere in it. That is an alias question, and the
optimizer answers it for every local already. The frontend emits the copy and leaves it to be removed.

What follows from the order, without a further rule:

- `p = .{ .x = p.y, .y = p.x }`, `a, b = .{ b, a }` and `x, y = .{ move y, move x }` are swaps. So is
  `const q = &p; p = .{ .x = q.y, .y = q.x };` when `q` is not used afterwards.
- If the right-hand side leaves through `try`, `break` or `return`, the variable is untouched, including its
  ownership state.
- `x = next(&x)` is accepted when the result does not borrow from `x`: the borrow ends with the call.

## 5. Uses by name, loans, second names and exclusivity

One sentence: **a variable, or a part of it, cannot be assigned while something that refers to its old
value can still be used.**

- **X1.** Every variable is a place for the checker, whatever its type. Its fields are places inside it.
  Elements are not places (P5).
- **X2. Use by name.** Outside the commit, every mention of a variable that needs an address yields a
  pointer of type `&T` or `[]T`. This covers reads (`x.f`, `x[i]`), `&x`, `&x.f`, `&x[i]`, `x[a..b]`, the
  coercion of `&x` to a slice, a method receiver, a pointer capture, and the payload forms `opt.?` and
  `try eu` on such a pointer. The checker handles the pointer exactly as it handles the binding pointer of
  a constant today (`Check.zig:2986-3053`; a field at `2886-2950`; `try` at `3371-3395`), with one
  difference. Spelled out, so that each part can be tested:
  1. **It names the variable's place.** Use after move, a missing part, and the place of a field are
     decided against the variable. Everything that refers to a place is linked to the place of its
     operand by one function (`placeOf`). That holds for the pointer forms: a cast, a field pointer, a
     payload pointer and the pointer that `try` yields, which today have no link (V4-G1). It holds
     equally for a copy of an owned value: a load, a payload value, a field value, a spilled copy. Two of
     these link to an instruction that is not a place today (V6-G2).
  2. **A move by name goes through it** (`owned_slot_ptrs`): `move x.f`, a by-value receiver as in
     `buf.append(b)`, and the same on a payload, `opt.?.append(b)`. A move through a pointer that came from
     elsewhere (a parameter, a call result, a load from memory) stays the error it is today.
  3. **It carries the loans of what is stored in the variable**, as its own origin and as the origin of
     what it points to (`local_slot_root`, `slot_origins`). A helper that returns something from behind its
     argument keeps those loans.
  4. **It carries a loan on the place it points to.** Through an element step, that is the array.
  5. **The difference: it is never exempt from the loan check** (`binding_ptrs`).

  The implementation is one code path with the constant's, not a second handler that repeats a list.

  **I1. A move is recorded against the id of a place.** The id is an instruction that creates a value
  (a slot, a parameter, a call result, a `move`), or the first projection of a field, which the checker
  registers as the field's id (`Check.zig:1562-1572`). Two assertions keep this; a violation of either is
  an internal compiler error.
  - **I1a.** A pointer through which an owned value is loaded has a link (`aliases` or `ptr_place`), or
    is itself a slot or a parameter. A pointer form that item 1 forgets then stops the compiler; it does
    not leave a moved value alive.
  - **I1b.** Where a link is written, its target is an id: `ptr_place` has no entry for the target, or
    the entry is the target itself. A later projection of a field fails this test.

  Neither assertion asks whether the id is in `state.places`: the handlers that make a link enter there
  whatever they computed (`Check.zig:2528`, `2431`). A load through a raw pointer is outside both; the
  pointer instruction stands for the place, as it does today.
- **X3.** An assignment to a place `P` is rejected when
  - (a) a value that carries a loan overlapping `P` may still be used after the assignment; or
  - (b) the assigned value carries a loan overlapping `P`; or
  - (c) a second name of a value in a place overlapping `P` may still be used after the assignment.

  Two places overlap when they are the same or one is inside the other. "May still be used" is the
  checker's existing notion: on some path, by a destructor that still runs, in a later iteration of a loop,
  or by a task until its scope has ended.

  A **second name** is a copy of an owned value that was read without `move`: a constant bound to it, a
  by-value capture of its payload, an unnamed temporary, and a pointer to any of these, together with the
  slot that the compiler makes when the address of such a copy is taken. Today's checker ties such a copy
  to the place it was read from (`Check.zig:2427`, `2526-2527`, `2967`, `2973`, `3045-3047`), and a use
  under either name is checked against the one place. That is sound while a moved place stays moved. An
  assignment makes the place valid again, so (c) ends the names first. For (c), the end of the name's
  scope counts as a use, whatever the state of the place is then: the name would be destroyed there.
  Plain data has no second names.

  **I2. Everything that names a place overlapping `P` is checked by (a) or by (c).** Today's checker
  exempts a constant's own slot and pointer from the loan check, because a constant does not change
  (`binding_ptrs`, `Check.zig:1748`). The slot and the pointer of a spilled copy are exempt in this way,
  and they name the place that the copy was read from. So (c) takes every instruction that names a place
  overlapping `P`. It leaves out the slot of the variable itself, which is what is assigned, and the
  pointers into that slot that are not exempt, which (a) checks. For a variable `x`: `&x` and `&x.f` fall
  under (a); `const b = x;` and `&b` fall under (c).
- **X4.** Loans travel as they do today: through calls according to `region(...)` annotations and inferred
  summaries, into aggregates, and into variables. A variable carries the loans of every value that was
  assigned to it, for as long as it is used (`Check.zig:2458`). This is sound and loses precision: after
  `s = &b`, an earlier `s = &a` still blocks assignments to `a`. Stage B can refine it.
- **X5.** A value assigned to a variable must be valid where the variable was declared: it must not borrow
  from a local of a deeper block or from a region that was not open at the declaration, and it must not
  hold a task handle of an inner scope. This is the existing check at `Check.zig:2445`, on the checker's
  existing depth. Two things make it hold in every build:
  1. Sema keeps the AIR block of every source block that declares a named run-time local, and the block
     of every inline call, whether or not the module is stripped (stage A0). Today both depend on debug
     information (`Sema.zig:6005`, `6028`, `5546`; `7509`). The checker then sees the same nesting in
     every build.
  2. **B1, a requirement on every backend:** the storage of a local stays valid until its function returns.
     Section 12 says for which backends this was read. It is what makes a pointer to an unnamed temporary
     of an elided block harmless, and it is what the `dereferenceable` attribute on safe references
     already assumes (`llvm.zig:3960-3968`). A local in a loop body is written again in the next round;
     that case is covered by the depth of the loop, which is never elided.
- **X6.** The existing rules against moving, freezing and destroying a borrowed value are unchanged. They
  now also see the pointers of X2.

Programs that X2 and X3 reject:

```gig
var x: u32 = 1;
const p = &x;
x += 1;                              // X3a: `p` is used below
return p.*;

var pts: [2]Pt = ...;
const view: []Pt = &pts;
pts[0].x = 9;                        // X3a with P5: the place is `pts`
return view[0].x;

var u: U = .{ .a = .{ .p = &page } };
u = .{ .b = &u.a.p };                // X3b: the new value borrows from `u`

var conn: unique Conn = try open(io);
close(move conn);
const view2 = conn.buf.asSlice();    // X2.1: `conn` was moved

var inner: Inner = .{ .ptr = &page };
var outer: Outer = .{ .inner = &inner };
const q = &getInner(&outer).ptr;     // X2.3: the result carries the loan on `inner`
inner = .{ .num = 0x41414141 };      // X3a: `q` is used below
return q.*.*[0];

var opt: ?unique Buf = makeOpt();
if (opt) |v| {                       // no `move`: `v` is a second name of the payload
    opt = null;                      // X3c: `v` is used below, and ends below
    consume(move v);
}

var y: unique Buf = Buf.init(a);
const b = y;                         // a second name of the value in `y`
const r = &b;                        // a pointer to the copy: exempt from X3a, so X3c takes it (I2)
y = Buf.init(a);                     // X3c: `r` is used below, and `b` ends below
use(r.asSlice());
```

Programs that they accept: `inspect(&x); x += 1;`. `buf = try buf.append(b);` (X2.2: the receiver is a move
by name; the copy is consumed before the commit). With `const name: []u8 = &pair.a;` alive, `pair.b += 1`
(X2.1: the loan is on the field). `if (opt) |v| { use(&v); } opt = null;` (the name ended before the
assignment). `const old = move opt; opt = null; if (old) |v| consume(move v);` (`old` owns the value and
is a place of its own).

### 5.1 Writes through a pointer, and the raw door of `unsafe` code

Safe code has one door (R1). Today's compiler has two more, and stage A0 closes them (V6-G3): a cast
chain of `@constCast` alone is not checked for `unsafe` and yields a mutable pointer, and the memory
builtins accept one. `@memset(@constCast(&c), 0)` writes to a constant in safe code.

- **W1.** Every pointer cast requires `unsafe`: `@ptrCast`, `@alignCast`, `@addrSpaceCast`, `@constCast`
  and `@volatileCast`, alone or in a chain.
- **W2.** A mutable pointer that is not raw is not a type of the language. It is the compiler's type for
  a slot, and no expression has it. `@constCast` on a safe reference is an error unless its chain ends in
  a raw pointer.
- **W3.** A builtin that writes through a pointer operand requires `unsafe`: `@memcpy`, `@memmove`,
  `@memset`, `@cVaArg`, `@cVaCopy` and `@cVaEnd`. The atomic builtins and a store through a raw pointer
  require it today.

`unsafe` code needs a door of its own: a buffer on the stack that a system call or an `unsafe fn` fills.
Today `lib/std` makes it from a constant and casts the constness away
(`@ptrCast(@constCast(&cell.items))`; 54 of the 64 uses of `@constCast` in `lib/std` are of this kind, by
a text count). For a variable the `@constCast` would say something false, and it is not needed:

```gig
var words: [80]u32 = @splat(0);
unsafe {
    const w: [*]raw u32 = @ptrCast(&words);      // U1
    schedule(w, block, 0);                       // an `unsafe fn` that writes `w[0..80]`
}
const first = words[0];                          // safe code sees what was written (U2.3)
```

- **U1. The form.** In `unsafe` code, `@ptrCast(&place)` whose result is a mutable raw pointer needs no
  `@constCast` when `place` is a place of a variable by P1 and P2. The cast may stand in a chain with the
  other pointer casts. In every other respect it is the cast of the reference `&place` to a raw pointer,
  which the language has today. The variable counts as assigned (V3). Nothing else changes:
  - `&place` anywhere else is `&T` (X2), and a cast of it to a safe reference is a use by name with its
    loan;
  - for an operand that is not a place (`&s.len`, `&u.a`, `&sl[i]` on a slice, a step through a `frozen`
    value), `@constCast` is required as before;
  - a safe reference and a raw pointer convert into each other only through a cast
    (`Sema.zig:30440-30444`), and a cast requires `unsafe` (W1);
  - P3 and P4 are rules for safe code and do not apply.
- **U2. What the compiler does.**
  1. The pointer addresses the variable's own storage for as long as the variable is in scope.
  2. The cast is a use by name of its operand: a variable or a field that was moved is rejected. Its
     result is a raw pointer, and the checker does not follow it, as with every raw pointer that is made
     from a reference: it has no loan, and a store through it is not a commit. X3, O1 and O2 do not apply
     to it.
  3. Safe code reads a variable from its storage at every use, and a commit is a store to that storage.
     What was written through the pointer is what the next read sees.
- **U3. What the author of the `unsafe` code must keep.** These are the rules that the checker keeps for
  safe code. Nothing checks them here, as with every use of a raw pointer.
  1. The pointer is used only while the variable is in scope. (B1 is a property of the backends, not a
     permission.)
  2. Nothing is written while a safe reference or slice into the variable may still be read (G1).
  3. Every write leaves a valid value of the variable's type.
  4. A write does not change what the variable owns: it does not replace an owned value, does not copy
     one out, and does not fill a variable that was moved out.
  5. A reference that is written into the variable stays valid for as long as the variable holds it. The
     checker learns the loans of a variable from its commits (X4); it does not know of this one and will
     not reject an assignment to its target.
  6. The pointer reaches a task only through a further `unsafe` (`Sema.zig:37134`), and then freedom from
     data races is the author's to show.

  When these hold at the moment control returns to safe code, G1 to G6 hold as they do without U1.

## 6. Loops

- **L1.** The checker analyses a loop until the state at its head no longer changes. The state of each new
  round is the state at loop entry joined with the states at all back-edges. This holds for `while` and
  `for` (`.loop`, `Check.zig:3575`) and for labeled `switch` loops (`.loop_switch_br`, `Check.zig:3456`).
- **L2.** There is no limit after which checking continues. An implementation limit ends in a compile
  error.
- **L3.** A drop marker does two kinds of work, and they are separated.
  - In every round: the transitions of the abstract state (`places`, `dropped`, `parted`), the check that
    nothing borrows what is destroyed, the test for a value of an outer scope that an inner name destroys
    (`drops_run`, `Check.zig:2618`), and a record of the join of the place states the marker was reached
    with.
  - Once, when the function is done: removal of a marker, the rewrite to a conditional drop, allocation of
    flags. They are decided from the recorded join.

  A verdict (`must_consume`, `tail return`) may be given in the round or afterwards. The result is the
  same, because a place state only grows from round to round (`Check.zig:258`).
- **L4.** A `scope` or `region` opened in the body must be closed at every back-edge. The check exists for
  scopes (`Check.zig:3599-3612`) and is added for regions.

## 7. Owned variables

- **O1.** `x = e` on an owned variable: after `e` has been evaluated (it may contain `move x`), what `x`
  still owns is destroyed, then the value is stored and `x` owns again.
  - moved on every path (`buf = try buf.append(b)`): nothing is destroyed;
  - owned on every path (`buf = Buf.init(a)`): the destructor runs; for a `must_consume` type this is an
    error;
  - moved on some paths: the destructor runs under the drop flag; for `must_consume` an error.
- **O2. A place becomes new.** The checker has one event for this, at two points today: the instruction
  that is the root of a place, each time it runs (`Check.zig:2309-2310`), and a store that gives a slot a
  new value (`Check.zig:2492-2497`; today that is the store by which `continue :sw` re-enters a labeled
  `switch`). A commit is such a store. The event has three consequences, and each is attached to the event,
  not to a list of cases:
  1. **State.** The place is `initialized` and whole, whatever the stored value is, also a constant such
     as `null`. Line 2492 skips a constant today. Stage A0 removes that guard, because `continue :sw` can
     store one (V6-G5b).
  2. **Flags.** The drop flags of the place and of every place inside it are cleared. A flag is thus set
     exactly when its place has been moved out since it last got a value. A commit to a part does not
     touch the flag of the whole (this matters from stage B on).
  3. **Names.** No second name of the old value may still be used (X3c).

  Two details of item 2. The id of a field's place is the first projection of that field, which can sit in
  a branch; the flags are cleared at the root, not there (V4-G2). And one point is known to lowering
  only: the loop it builds for a self-tail call. The parameters get new values at its head, and their
  flags are cleared there (`Lower.zig:775-864`).

  Item 2 is missing in the compiler today (N2; third review, 2.2) and is fixed in stage A0. A flag must
  not be cleared at a drop marker that the checker removes: such a marker can belong to a second name of a
  place that stays in scope.
- **O3.** The destructor of the old value runs while the new value exists. The new value therefore cannot
  borrow from the old one: the existing check on destroying a borrowed value rejects it, and so does X3b.
- **O4.** `move x.f` is allowed where it is today: for a struct without its own destructor, whose owned
  fields have one drop marker each (`emitGigDropImpl`). It leaves `x` without a part. In stage A only an
  assignment to the whole variable makes it complete again; its markers destroy the parts that are left. A
  field of a variable that was moved as a whole cannot be read or assigned: this is the existing check
  (`Check.zig:1682-1703`), reached through X2.1.
- **O5.** `tail return` is blocked by a value that its frame still owns on some path. Today a value that
  is owned on every path blocks it (`Check.zig:2652`), and one that is owned on some paths is destroyed
  before the call (lines 2623-2647). Stage A0 makes this one rule, for constants and variables alike. It
  is a stricter verdict on programs that compile today.
- **O6.** Compound operators apply to numeric and vector types, which are not owned.

## 8. Concurrency

- **C1 (stage A).** An argument of `spawn` must not carry a loan on a variable. A task borrows constants,
  parameters and frozen values, exactly as today. To give a task something that was built with `var`, bind
  it to a constant first, or build it in a function:

  ```gig
  const table = buildTable();          // `var` is used inside `buildTable`
  const sum = scope(io) blk: {
      const t1 = spawn worker(&table, 0, io);
      const t2 = spawn worker(&table, 1, io);
      break :blk (join t1) + (join t2);
  };
  ```

  The check is made at the `spawn`, on the origin of each argument. It depends on X2 and on nothing else:
  not on liveness, and not on every store being found. A loan on a variable reaches the argument directly
  (X2.4) or through a variable or constant that holds the pointer (X2.3, X4). A pointer to a second name
  of a variable's value carries the loan as well, because the name shares the variable's place. G6 then
  holds for the same reason as today: nothing a task can reach can change.
- **C2 (stage B).** C1 is lifted. X3a and X3c apply with the rule that the arguments of a `spawn` are in
  use until the scope has ended (`Check.zig:1132-1136`; the end of the scope is registered before any
  `defer` of the body, `AstGen.zig:1454-1464`). A variable declared outside the scope can then be read by
  its tasks, cannot be assigned inside the scope after the first `spawn`, and can be assigned again after
  it. From here on race freedom rests on X2.3 and X3c being complete, which is why it comes second.
- **C3.** Unchanged in both stages: a variable declared inside a scope cannot be borrowed by a task of that
  scope (`Check.zig:2787`), and a task handle cannot be assigned to a variable that outlives the scope (X5).
  A raw pointer to a variable (U1) cannot be an argument of `spawn` in safe code, like any raw pointer.

## 9. Relation to proposal 1

| Proposal 1 (revised) | With this proposal |
|---|---|
| F3 fold, F4 scan, F5 `while` with state, stages 2a and 2b | Dropped. A variable expresses them, and both designs claim `: (...)` after a loop header. |
| F1 array-producing `for`, F2 spread | Kept. An array of owned elements cannot be built in a variable without a dummy value. |
| F6 `join` of several handles, F7 `with` order, F8–F10 | Kept, independent. F7 gains weight: `with` is how an owned field is replaced (P4). |
| F11 `wipe_on_drop` | Kept, with W5: the temporary of step 2 of an assignment to such a variable is wiped after the commit. The compiler creates it and knows when it ends. |
| Stage 0, item 1 (guard the `std.mem` array helpers) | Still needed. With a variable, `arrayWith` and `arrayFromSlice` become safe for plain element types; owned element types wait for F1. |

## 10. Not included, and decisions

| Not included | Reason |
|---|---|
| V6 of v1, the `defer` rule | Not a safety rule; forbids `errdefer` rollback counters. |
| A union payload, an optional payload or `.?` as a place step | The tag check would have to be part of the commit, which could then fail (A3). Assign the whole value. Stage B. |
| Storing an owned value into a part of a variable | Needs field re-initialization and un-parting in the checker. Use `with`. Stage B. |
| Tasks borrowing a variable | C1. Stage B. |
| Replacing a variable's origin on assignment | Precision only (X4). Stage B. |
| An assignment that ends second names instead of being rejected | It would accept `if (opt) \|v\| { opt = null; }`. It needs a set of ended names per path and a check at every use. A relaxation of X3c; stage B or later. |
| A4, building the value in the variable | No sound condition that the frontend can decide (section 4). |
| A mutable pointer of any kind in safe code | R1. |
| `var` at container level, as a parameter, field or capture | G2, G3. |
| `gig_var_end`, source depth in `slot_env` (v3) | X5 keeps one scale. |
| `must_consume` and `deinit` as conditions of P3 (v3) | They would make assignment stricter than `with` on the same value, and add a third boundary. See D1. |
| Relaxing `with` to the literal predicate; closing types that have a destructor | Options L and E of D1, below. |
| A conversion from `&x` to a raw pointer without a cast | Safe references and raw pointers convert only through a cast today. U1 keeps that. |
| Following a raw pointer in the checker | It cannot be complete: a raw pointer can be stored anywhere and cast to an integer. U2 says so, and U3 names what the author keeps. |
| The body of a C-variadic function | `@cVaArg`, `@cVaCopy` and `@cVaEnd` take a mutable pointer to the argument list that is not raw (`Sema.zig:21591-21598`). W2 leaves no way to make one. Nothing in `lib/` or `test/` uses them. Separate work. |
| A repair of `@Pointer` | The builtin aborts the compiler today (`lib/std/meta.gig:151`). Its code takes `const` from its argument and ignores `is_raw` (`Sema.zig:20576-20588`). A repair must keep W2: no mutable pointer that is not raw. |
| "Never assigned" decided in Sema (v7) | D4, below. |
| A gate on the memory builtins that depends on the kind of pointer (v7) | D3, below. |
| A raw door made from the slot (v6, v7) | D5, below. |

D1 and D2 were open from v4 to v6 and were taken in v6. D3 to D5 are taken here; v7 chose differently on
each. D3 is part of stage A0, the others of stage A.

- **D1. Building and changing are two boundaries, and assignment uses the one of `with`** (P3). A literal
  is guarded by `gigRequireSafeContainerInit`. `with` is guarded by the same function and, outside the
  defining file, by a test for a raw pointer at any depth (`Sema.zig:36707-36716`). The difference has a
  reason. A literal needs every field, so it builds only what the code can obtain. `with` keeps the fields
  that it does not name, so it can change a value that the code could not have built. v4 to v6 gave
  assignment the weaker of the two, and with it something that `with` refuses today (third review, 7.1).
  Not taken:
  - *Option L: one predicate for all three, the literal's.* It relaxes `with` and opens the same case.
  - *Option E: a type with a destructor is closed outside its file.* It rejects literals that compile
    today, and nothing in this plan needs it. It can be proposed on its own.
- **D2. `unsafe` code gets a raw pointer to a variable with one cast** (U1–U3): `@ptrCast(&place)`. It
  replaces `@ptrCast(@constCast(&cell))` on a constant, which is how `lib/std` writes to a local today.
  The step from a safe reference to a raw pointer stays a cast and stays in `unsafe`. The checker does
  not follow the pointer. U3 lists what the author must keep.
- **D3. A builtin that writes through a pointer requires `unsafe`, whatever the pointer is** (W3). Not
  taken: `unsafe` only when the pointer is raw (v7). That rule is right as long as no other mutable
  pointer exists. W3 does not need to know.
- **D4. "Never assigned" is decided in AstGen** (V3). Not taken: Sema (v7). Sema analyses one
  instantiation at a time, skips a branch that is dead at compile time, and skips a function that nothing
  references. The cost: a variable that is only cast to a safe reference with `@ptrCast(&x)` is not
  reported.
- **D5. The raw door is the cast of a reference.** Not taken: a pointer made from the slot (v6, v7). That
  is a second producer of a mutable pointer. It needs a set in Sema and a case in the checker, and reading
  found four defects in it before it was built (V6-G4). The cast of a reference to a raw pointer exists
  and `lib/std` uses it; U1 removes one word from it.

## 11. Implementation

The rules above are the specification. This section is one way to implement them. It is ordered so that the
repairs to existing mechanisms come first and can be tested before the language changes.

### Stage A0: groundwork (no new syntax)

1. **`lib/std` markers** (R-G1, V4-G4). Add `pub const unsafe_init = true;` to `std.fs.Dir.Iterator`,
   `std.fs.File`, `std.fs.Dir` and `std.process.Child`, and give the literals inside `lib/std` that build
   them an `unsafe`. The first closes an out-of-bounds write. The other three keep a literal from skipping
   `must_consume`; descriptors can be made from numbers by safe code in any case (`File.fromHandle`).
2. **The write gate** (V6-G3; W1–W3). `girPtrCastNoDest` (`Sema.zig:22879-22911`) calls `requireUnsafe`
   as `ptrCastFull` does (`Sema.zig:22276`), and rejects a `const` cast of a pointer that is not raw.
   `girMemcpy` (`Sema.zig:25105`, also for `@memmove`), `girMemset` (`Sema.zig:25368`) and the three
   `@cVa…` builtins (`Sema.zig:21591`) call `requireUnsafe`.
3. **Links and I1** (V4-G1, V6-G2). `placeOf` (`Check.zig:1557-1560`) also looks up `ptr_place` for the
   instruction that `aliases` leads to. The spill store (`Check.zig:2426`), the load
   (`Check.zig:2521-2527`) and the handler of casts and payloads (`Check.zig:3005`, `3045`) link to
   `placeOf` of their operand. Payload pointers (`Check.zig:3018-3047`) and `try_ptr`
   (`Check.zig:3371-3395`) get a link, and `try_ptr` gets the `pointee_origins` of its operand. I1a is
   asserted at the load of an owned value, I1b where an entry of `aliases` is written.
4. **L1, L2** for `.loop` (`Check.zig:3575`) and `.loop_switch_br` (`Check.zig:3456`): iterate on the joined
   state until `mergeChanged` reports no change; a limit ends in an error.
5. **L3 and O5**: keep the state transitions of `gig_drop` in the pass; move marker removal
   (`Check.zig:2621`), the conditional rewrite and flag allocation behind `checkBody`. Reject a marker in
   tail position for `maybe_moved` as for `initialized`.
6. **L4**: record the active regions at loop entry and compare at `repeat`.
7. **O2** (N2, V4-G2, V6-G5b). State: the store handler makes the slot new for a stored constant as well
   (`Check.zig:2492`). Flags: the checker records every point where it makes a place new (the two points
   of O2), with the place. After convergence, when the flags are known, it hands lowering a table from
   those instructions to the flags of the place and of the places inside it. Lowering clears them there,
   and at the head of the self-tail loop for the flags of parameters. Lowering rewrites a body in place
   and cannot make it longer (`Lower.zig:705-740`). A reset therefore takes the position of its
   instruction as a block, as the marker of a move does (`Lower.zig:334-356`). A parameter needs none: its
   flags start cleared.
8. **X5, block structure** (N3, V4-G5a). In `addDbgVar`, set `need_debug_scope` for a named run-time local
   before the test for a stripped module (`Sema.zig:6005`). In `inlineCall`, keep the block whenever the
   call is neither at compile time nor inside `@TypeOf`; the strip setting chooses only the tag
   (`Sema.zig:7509-7512`).

Today's test suite is the oracle for items 4 and 6 and for the restructuring in item 5: it must accept and
reject the same programs. The other items change a verdict or the output of a program on purpose. Each of
them gets a test that shows today's behaviour before the change is made.

### Stage A: the language

1. **Tokenizer, parser.** Restore `var`, the assignment operators and the `while` continue step. Reject
   `var` at container level with a Gig diagnostic. Parse the left side of an assignment as a place (P1, P2)
   and reject other forms there with a message that names the alternative.
2. **AstGen.**
   - A result location that only the commit step requests. `localVarRef` returns the slot for it. For
     `.ref`, `.ref_const` and `.ref_coerced_ty` it returns a pointer made by a new instruction (X2). The
     instruction is not `make_ptr_const`, which tells Sema that a slot will not change any more.
   - `assign`, `assignOp`, the shift forms and both destructuring functions share one lowering of A1. The
     commit is one instruction per place that carries the variable, the field steps of P5, the remaining
     steps, and the value. It is preceded by the drop marker of O1 and followed by the wipe of W5 where
     they apply. The right-hand side never gets the slot as its result pointer.
   - A marker after the initializer of a `var`, with the slot as its operand. Stores before it
     initialize; stores after it are assignments.
   - A drop scope for a variable that may own a value, reading through the slot.
   - The raw door (U1). `ptrCast` already peels a chain of cast builtins down to its operand
     (`AstGen.zig:9238`). When the chain contains `@ptrCast` and the operand is `&place` with a variable
     at its root, AstGen marks the cast and attaches the path of the place: the variable and its steps.
     The operand itself is lowered as always, to the reference of X2.
   - V3 counts a commit and a marked cast. A plain `&x` no longer counts (`AstGen.zig:8708`).
3. **Sema.** A slot is a variable's when its marker is analysed. This covers every instruction that
   allocates one: typed, inferred, with `align`, in a destructuring (V6-G5a). Record the commit stores
   with their place. Lower the new pointer instruction so that it is never folded to a comptime-known
   constant. Enforce P2, P3 and P4 when the commit is analysed. P2 is a walk over the type of the variable
   along the steps of the place. P3 calls two checks that exist; the second is moved out of
   `girGigUniqueUpdate` (`Sema.zig:36708-36716`) into a function that `with` and the commit share. For a
   marked cast whose destination is a mutable raw pointer, Sema runs the walk of P2 on the attached path.
   If the walk accepts it, the check for a discarded `const` is skipped (`Sema.zig:22586-22594`). Nothing
   else differs from the cast of a reference.
4. **Checker.** A variable slot is a place (X1). The new pointer takes the branch of the binding pointer
   and skips `binding_ptrs` (X2). At a commit: X3a with the place from the recorded path, X3b on the origin
   of the value, X3c, the check that the variable is not moved for a commit to a part (O4), then the
   existing store handling (O2). A store into a variable slot after its marker that is not a recorded
   commit is an internal compiler error; the assertion is about stores whose destination is not a raw
   pointer. C1 at `gig_spawn`.

   X3c uses the liveness that X3a uses. The liveness pass follows an instruction if it is a slot or its
   type contains a borrow or a task handle (`Check.zig:726`); instructions of an owned type are added. At
   a commit to `P`, a place of the variable with slot `S`, the checker walks the instructions that name a
   place overlapping `P`: those with an entry in `aliases` or `ptr_place` whose `placeOf` overlaps `P`.
   It leaves out `S`, and each pointer into `S` that the loan check does not exempt (`localSlotRoot` is
   `S`, and the pointer is not in `binding_ptrs`): X3a checks those (I2). It rejects if one of the rest
   is live after the commit, in normal use (`isLiveAfterNormal`) or by a drop marker (`isLiveAfterDrop`).
   The second test is not combined with `holderDropStillActive`, as it is in the loan check
   (`Check.zig:1752`): the commit makes the place valid again, so a marker that would have found it moved
   finds a value. An instruction in the walk that liveness does not follow is an internal compiler error.

   The raw door needs nothing here. Its cast takes the checker's ordinary branch
   (`Check.zig:2986-3053`): the operand is checked for a move (`Check.zig:3002`), and the result has a raw
   pointer type, which carries no loan (`Type.zig:369`).
5. **Lowering.** Nothing beyond stage A0, item 7: a commit is a store that makes a place new.

### Stage B: relaxations, each with its own tests

C2; owned values in fields and array elements; payload steps; replacement of origins on whole assignment;
an assignment that ends second names.

## 12. Assumed, not verified

Nothing was run. These points carry the argument and should be the first tests. "Read by both" means that
the third response reports the same reading. It is still a reading.

1. **The loan tracking is complete for plain data.** X2 puts every variable into machinery that was audited
   for owned values. R-G2, N1 and V4-G1 are three gaps of this kind that reading found. I1 makes a
   missing link to a place fail closed. For a missing loan there is no such assertion, and a test campaign
   like the earlier audits is the only way to find the rest. This is the main risk of stage A.
2. **The list of second names is complete.** The checker ties a copy to a place at five points
   (`Check.zig:2427`, `2527`, `2967`, `2973`, `3046`), in `aliases` or in `ptr_place`. X3c walks both
   maps, so a sixth point that uses them is covered, and I1b keeps a link from ending beside a place. A
   copy that the checker does not tie to its place at all would be missed, but it would also be a defect
   today. Read by both.
3. **X3c's liveness.** I read that the liveness pass marks every operand through one function
   (`markHolderRef`, `Check.zig:826`) and has a case for drop markers (`Check.zig:1128`). That owned
   values work as holders without further change is assumed. So is the cost: the liveness sets get wider
   in functions with many owned temporaries.
4. **The defects of today's compiler are real**: V4-G1 (double destruction through a payload pointer);
   V6-G2 in its destructuring form (double destruction through a field value); V6-G3 (a write in safe
   code); N2 and the dispatch store (a skipped destructor); N3 and V4-G5a (verdicts that depend on
   `-fstrip`). Each is one small program; the fourth review lists the new ones in its section 5.
5. **B1 holds on every shipped backend.** I read LLVM (no lifetime markers are emitted), C (locals are not
   reused, `c.zig:3296`), x86_64 (`freeValue` does not release stack slots), aarch64 and wasm (slots are
   allocated from a size that only grows). The responses report the same for riscv64, loongarch, sparc64
   and spirv. `spork8` does not implement `alloc` yet.
6. **Every named run-time local is declared in a block that reaches Sema as a GIR block.** I checked
   unlabeled blocks (`AstGen.zig:2839-2860`). The third response reports labeled blocks and the bodies of
   `while` and `for` (`AstGen.zig:2931`, `6846`, `7251`).
7. **A load copies.** True in the LLVM backend (`FuncGen.zig:6755-6785`) and the C backend
   (`c.zig:3372-3425`); reported for the others. If a backend returned a pointer into the variable instead
   of a copy, a plain value read before an assignment could change afterwards.
8. **The attributes that the LLVM backend emits stay true**: `readonly` on `&T` parameters, `noalias` on
   `unique` and `frozen` pointer parameters, `dereferenceable` on safe references (`llvm.zig:3945-3982`). I
   see no conflict: no callee writes through `&T`, and X5 with B1 keeps references valid. Read by both.
9. From v2, reported as verified by the first response and not re-checked by me: the type of a place is
   known without evaluating its index expressions; bounds checks cannot be switched off in safe code; a
   pointer to `comptime var` memory cannot reach run time.
10. **`lib/std` has no further type like `Dir.Iterator`.** The second response reports a reading of all
    154 files. My own search was a filter by file.
11. **Stage A0, items 4 and 6 and the restructuring of item 5, change no verdict** on today's suite, and no
    test depends on a conditional drop before a `tail return` (text search only, by both sides).
12. **P3 covers every way to change a field in safe code.** With W1–W3 the ways to write are the commit and
    `with`. The list of builtins that write through a pointer is taken from `src/frontend/BuiltinFn.zig`.
    That nothing else reaches the storage of a variable (a result location, a builtin that I did not
    class as writing) is assumed.
13. **U2.3.** A run-time variable is never folded to a constant by Sema, and no backend forwards a stored
    value past a write through a pointer that came from the same slot. The first is Zig's rule for `var`,
    and the third response read that Sema registers only the slots of constants for folding
    (`Sema.zig:3433`, `3462`, `3961`, `3991`). The second is the ordinary treatment of a local whose
    address escapes. With D5 the raw pointer is derived from a reference to the slot; that no backend
    takes the storage of a local for read-only because a `&T` to it exists is part of this assumption.
    The attributes of point 8 are not affected: `readonly` on a `&T` parameter speaks about writes through
    that parameter, and `noalias` is not put on `&T`. Not tested.
14. **W1–W3 break nothing in the tree.** By a text search: `lib/std` does not call `@memcpy`, `@memmove`
    or `@memset`; `test/gig` calls them inside `unsafe fn`; all 64 uses of `@constCast` in `lib/std` stand
    in a chain with `@ptrCast`; the one `@constCast` in the tests that stands alone has a raw operand and
    is inside `unsafe`.
15. **How a field read is lowered** (T1): to a field pointer and a load (`AstGen.zig:6401`,
    `Sema.zig:26750-26787`); a destructuring, to a field value (`AstGen.zig:11181`,
    `Sema.zig:28231-28272`). The verdict on the programs of V6-G2 depends on it, and the two sides read
    it differently.
16. **The effect of V6-G5b today** is a rejected program, not a skipped destructor (`Check.zig:2492`,
    `2510`). The fix is the same in both cases.
17. **`@Pointer` aborts the compiler today.** That is a note in `lib/std/meta.gig:151`; I did not run it.
    If the builtin works for some arguments, W2 has a hole until it is repaired (section 10).

## 13. Tests that each stage owes

Every program in the right column runs on the LLVM backend, with `-ofmt=c`, stripped and not stripped.

| Stage | Must be rejected | Must run correctly |
|---|---|---|
| A0 | a region escape through a rotation of 17 borrow variables, in a `while` loop and in a labeled `switch`; safe literals of `File`, `Dir`, `Dir.Iterator` and `Child`; `const p = blk: { const inner: u32 = f(); break :blk &inner; };` and an `inline fn` that returns `&inner`, stripped; use of `opt` after `opt.?.deinit()`; `(try eu).deinit()` twice; `if (opt) \|*p\| consume(move p.*);` followed by a use of `opt`; the same three on a field, after an earlier `&s.opt`; a conditionally moved local at a `tail return`; a lone `@constCast(&c)` on a safe reference, outside `unsafe` and inside it (W1, W2); `@memset(@constCast(&c), 0)`; `@memset` and `@memcpy` on a raw slice outside `unsafe` (W3) | the existing suite; the loop of N2 destroys all three values; a field moved in one round and not in the next (V4-G2); a parameter moved in one round of a self-tail call and not in the next; the labeled `switch` of the third review, 2.2, destroys both payloads; `const b2 = try opt.?.append(1)` destroys once; `inspect(&pair[0]); const buf, _ = pair; return buf.append(1);` destroys once, and so does `if (opt) \|v\| consume(move v);` on a destructured optional (V6-G2); the two field forms of the third response destroy once before and after the change (T1); a labeled `switch` whose prong moves its capture and continues with a constant (V6-G5b); a lone `@constCast` on a raw pointer inside `unsafe` |
| A, declarations | `var` at container level, as parameter, field or capture; no initializer; safe `= undefined`; never assigned; shadowing; access from a nested container; never assigned although `&x` is taken or `@alignCast(&x)` is applied | typed and inferred `var`; `comptime var`; declarations in a destructuring; the `errdefer` rollback; a `var` with `align(16)`, which is borrowed, assigned and refused by `spawn` like any other |
| A, places | `s.len = n`; `p.* = v`; `sl[i] = v` on a slice; `u.a = v` on a union; `opt.? = v`; `f.handle = 0` on a `File`; a field of an `unsafe_init` type; a field of a type with a raw pointer field outside its file; outside the defining file, a plain field of an owned value whose type holds a raw pointer at any depth (`r.head = n` of the third review, 7.1; `conn.bytes_sent += n` from another file); a field of a `frozen` variable; an owned field | `state.grid[r][c] ^= m`; `conn.bytes_sent += n` in the file that defines `Conn`, which holds an `Allocator` and has a destructor; from another file, a field of a plain struct that holds an `Allocator`; a `frozen` variable replaced whole; every verdict on `with` in the suite unchanged |
| A, order | | `a, b = .{ b, a }`; `x, y = .{ move y, move x }`; `p = .{ .x = p.y, .y = p.x }`; `const q = &p; p = .{ .x = q.y, .y = q.x };` straight and in the loop of the third review, 2.3; a failing `try` on the right leaves the variable and its ownership unchanged; `x += blk: { x = 5; break :blk 1; }` has the documented result; index expressions run once |
| A, use by name | read of a field, a borrow, and a method call on a moved variable (X2.1); a move through `&T` that came from a call; the first five programs of section 5; a pointer capture followed by an assignment to the array; a borrow stored in an outer variable and its source assigned in the next iteration; `outer = &inner` for an inner `var`, an inner `const` and a local of an `inline fn`, stripped and not | `inspect(&x); x += 1;`; `x = next(&x)`; `pair.b += 1` under a live `&pair.a`; `move x.f` and a by-value receiver on a variable (X2.2); `opt = try opt.?.append(b)`; `eu = try (try eu).append(b)`; the shrinking-slice loop |
| A, second names | `const b = x; x = e; use(&b);`; the same without the use; `const b = x; consume(move b); x = e;`; `if (opt) \|v\| { opt = null; consume(move v); }`; a `switch` prong with an owned capture that assigns the operand; `consume2(s.a, blk: { s = fresh(); break :blk 1; })`; a `defer` that uses a second name, with an assignment after it; `const b = x; const r = &b; x = e; use(r);` for a type with a destructor and for one without (I2); `while (c) { const b = x; inspect(&b); x = next(move b); }` for a type with a destructor (T3); `const a, _ = pair; pair = fresh(); use(&a);` | `if (opt) \|v\| { use(&v); } opt = null;`; `const old = move opt; opt = null; if (old) \|v\| consume(move v);`; `switch (move state)` with an assignment in every prong; a `switch` on an owned union with plain captures that assigns the operand; each destructor runs once; `while (c) { const b = move x; inspect(&b); x = next(move b); }` |
| A, owned | overwrite of a `must_consume` variable, straight and in a loop; move in a loop without assignment before the back-edge; `tail return` with a variable that owns on every path or on some; a new value that borrows the old one | `buf = try buf.append(x)` in a loop, no leak and no double free on both outcomes; the loop of review O1 destroys every value once; `if (c) close(move opt); opt = null;` then scope end; a variable declared in a loop body, moved on one exit and conditionally on another (N2 for `var`); a `wipe_on_drop` assignment leaves no copy |
| A, concurrency | `spawn f(&x)` for a variable: direct, through a constant, through a struct, through a call result, through a helper that returns from behind `&outer`, and through `&b` where `b` is a second name; a variable inside the scope borrowed by its task; a handle assigned to an outer variable | a variable copied into a task; a variable moved into a task and assigned again afterwards; tasks reading a constant that a function built with `var` |
| A, `unsafe` | `@ptrCast(&x)` to a raw pointer outside `unsafe`; `const p: *raw T = &x;` without a cast; `@ptrCast(&c)` to a mutable raw pointer for a constant `c`; the same without `@constCast` for `&s.len`, `&u.a`, `&sl[i]` on a slice and `&f.x` on a `frozen` variable; `@ptrCast(&x)` after `move x`, and `@ptrCast(&s.f)` after `move s.f`; a raw pointer to a variable as an argument of `spawn` in safe code; `const r: &U = @ptrCast(&x);` and `const r: []U = @ptrCast(&x);` used after `x = e` (a cast to a safe reference stays a borrow) | `var words: [80]u32`, filled through `@ptrCast(&words)` as `[*]raw u32` and as `[]raw u8` by an `unsafe fn` and read by safe code afterwards, also with `-OReleaseFast`; `@ptrCast(&s.buf[4])` on a field and an element; the same casts written with `@constCast`; a variable that is written only through the raw pointer is not reported as never assigned |
| B, C2 | assignment after `spawn` and before the scope ends, also from a `defer` inside the scope body; the helper case and the second-name case of the row above, with the variable assigned inside the scope | assignment before the scope and after it |

## 14. Estimate

| Part | Risk to memory safety or structured concurrency |
|---|---|
| Stage A0 | Low to medium. It makes existing analysis stricter and repairs existing mechanisms. Items 2, 3, 7 and 8 change behaviour that tests can pin down first. Items 2 and 3 fix defects that exist today: a write in safe code, and a double destruction on two paths. |
| Stage A0, the write gate (W1–W3) | Lowers risk. A program that calls a memory builtin or a lone `@constCast` in safe code stops compiling; a text search finds none in the tree. |
| Stage A, frontend (R1, R2) | Low. The mutable pointer has one producer and one consumer, and without A4 there is one way to store. The risk is a wrong lowering of A1 that is still a legal program with another meaning. |
| Stage A, checker (X1–X3) | Medium. Plain data enters the loan analysis for the first time (assumption 1), and owned values enter liveness (assumption 3). Four rounds of review each found something that still referred to the old value: a pointer without a loan, a pointer without a place, a copy, a link that ended beside the place. R8 names the property, I1 and I2 are its assertions; it should get an adversarial test round. |
| Stage A, P3 | Low. Two checks that exist, called from one more place. No program that compiles today changes its verdict. |
| Stage A, `unsafe` (U1–U3) | Low. There is no new mechanism: a cast that exists, with one check skipped for a place. Safe code is not affected. What remains is assumption 13. |
| Stage A, concurrency | Low. C1 keeps today's argument and depends on X2 only. |
| Stage B, C2 | Medium. Race freedom then depends on X3 and on liveness across the scope. |
| Stage B, owned parts | Medium. New state transitions in the checker (re-initialization of a part). |

Stage A alone covers every example of v1: the builder and hasher chains, the carry scan, the cancelable
scalar multiplication, `arrayWith` for plain element types, and the shrinking-slice parser loop.
