# Local `var` with one door for writes: plan v4

| | |
|---|---|
| Revises | [2-local-var-revised-carbon4max.md](2-local-var-revised-carbon4max.md) (v3, Gemini 4 Carbon) and [2-local-var-revised-fable5.2.md](2-local-var-revised-fable5.2.md) (v2) |
| Reviews | [2-local-var-review-fable5.2.md](2-local-var-review-fable5.2.md) (M1–M6, O1–O3, C1, C2, E1, E2), [2-local-var-review-carbon4max.md](2-local-var-review-carbon4max.md) (R-G1 to R-G5), [2-local-var-review2-fable5.2.md](2-local-var-review2-fable5.2.md) (N1 to N4) |
| First draft | [2-local-var-initial-carbon4max.md](2-local-var-initial-carbon4max.md) (v1, Gemini 4 Carbon) |
| Author | Claude Fable 5.2 |
| Date | 2026-12-18 |
| Compiler state | `c79effb9`. Names follow the working tree, where ZIR has since been renamed GIR (uncommitted; line numbers unchanged in the files cited). |
| Evidence | Reading of the sources only. Nothing was compiled or run. Section 12 lists what is assumed. |

This is a complete specification; it does not need v2 or v3 beside it. The surface is that of v1: `var` for
locals, `=`, the compound operators, the `while` continue step, and `&x` read-only. The architecture is
that of v2 and v3. Section 2 lists what differs from v3 and why.

## 1. Design rules

- **R1. One door for writes.** The storage of a variable is written by the commit step of an assignment
  (R2) and by nothing else. Every other mention of a variable is a *use by name*. A use by name is handled
  as a mention of a constant is handled today, with one difference: no pointer to a variable is exempt from
  the loan check (X2).
- **R2. Evaluate, then commit.** An assignment first evaluates everything it needs, to values. Then it
  writes. No user expression runs between the moment a place is located and the moment it is written.
- **R3. Every pointer to a variable names the variable and carries a loan.** What is true of the variable
  (moved, missing a part) is true of every access through the pointer, and an assignment sees every pointer
  that may still be used.
- **R4. The checker changes the program only after it has converged, and it fails closed.** Loop analysis
  runs to a fixed point. If it cannot finish, that is a compile error.
- **R5. Tasks see no mutable storage** (stage A). What a task can borrow is what it can borrow today.
- **R6. Owned values are replaced whole** (stage A). A part of a variable can be assigned only if the part
  is plain data.
- **R7. One mechanism per rule.** Where the compiler already decides a question (who may build a struct,
  how deep a block is, what a binding pointer means), this plan uses that mechanism and repairs it at its
  source. It does not add a second one beside it. Three of the four gaps found in v3 came from a parallel
  mechanism that did less than the original.

What stays true from today's Gig: a shared reference never sees its target change (G1); a call cannot
change the storage of its arguments (G2); there is no mutable state outside function bodies (G3); every
variable is initialized (G4); an owned value is destroyed exactly once, or consumed on every path when it
is `must_consume` (G5); tasks are free of data races (G6).

## 2. What differs from v3

| Rule in v3 | Here | Reason |
|---|---|---|
| R1, X2: a `var_borrow` with three listed duties | a use by name is handled as a constant's binding pointer, minus the exemption | N1, R-G2 |
| P2 | plus: no step through a `frozen` value | N4 |
| P3: four conditions (`unsafe_init`, direct raw pointer, `must_consume`, own `deinit`) | the predicate of struct literals; `with` unchanged; aligning the three is an open decision (section 10) | R-G1 |
| X5: source depth in `slot_env`, and `gig_var_end` | one depth scale; block structure independent of `-fstrip`; a stated requirement on backends | R-G3, N3 |
| L3: every verdict after convergence | changes to the program after convergence; verdicts in the pass or after | R-G4 |
| O2: flags cleared at commits | flags cleared at commits and where a place is created | N2 |
| Stage A0: three items | six items | N2, N3 |

Unchanged from v3: V1–V4, P1, P4, P5, A1–A4 with W5, X1, X3, X4, X6, L1, L2, L4, O1, O3, O5, O6, C1–C3, the
`unsafe_init` markers for `File`, `Dir` and `Child`, and the stages.

## 3. Surface

### 3.1 Declarations

```gig
var sum: u64 = 0;
var carry = @as(u64, 0);
comptime var i: usize = 0;
var a: u32, const tag = nextPair(seed);       // declarations in a destructuring
```

- **V1.** `var` declares a local in a function body, a `test` or a `comptime` block. It is not allowed at
  container level, on a parameter, on a field or on a capture.
- **V2.** An initializer is required. `undefined` requires `unsafe`, as for `const`.
- **V3.** A variable that is never assigned after its declaration is a compile error ("consider using
  'const'"). Unused variables and shadowing are errors as for constants. A variable cannot be named from
  inside a nested container declaration. All three checks exist in AstGen today.
- **V4.** `comptime var` behaves as in Zig. The checker of section 5 runs on run-time code; at compile time
  the evaluator checks every access itself.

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
- **P3.** A field step through a struct type is allowed where a struct literal of that type is allowed: the
  predicate of `gigRequireSafeContainerInit` (`Sema.zig:36954-36969`) is applied to every struct type on the
  path. That is: `unsafe` is required if the type declares `unsafe_init`, and, outside the file that defines
  the type, if one of its fields exposes a raw pointer. A field assignment has no permission rule of its
  own. A type that keeps a relation between its fields says so as it does today, and is then changed
  through its methods: `list = try list.append(x)`.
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
`for (arr) |x|` over an array variable iterates the copy taken when the loop starts, and `switch (u) |v|`
captures a copy. Pointer captures (`|*e|`) are uses by name (X2).

## 4. What an assignment does

- **A1. Order.**
  1. The index expressions in the places are evaluated left to right, each once, and bounds-checked.
  2. The right-hand side is evaluated to a value. Its result type is the type of the place, which is known
     without evaluating the place. The variable's storage is never the result location.
  3. Commit. For each target, left to right: a declaration is initialized; `_` discards; for a place, when
     it is a whole variable that is owned, what it still owns is destroyed (O1), then the value is stored.
     If the value of step 2 lived in a temporary of a `wipe_on_drop` type, the temporary is wiped (W5).
- **A2.** `p op= e` means `p = p op e`, with the index expressions of `p` evaluated once. The read of `p`
  therefore comes before `e`, and the operator's own checks (overflow, division by zero) are part of
  step 2.
- **A3.** In stage A the commit makes no checks: they are all in steps 1 and 2. The only user code in it is
  the destructor of an old value (O1). It receives that value, has no access to the variable, and in
  stage A always precedes a store to a whole variable, so no pointer into a part exists while it runs.
- **A4. Permitted optimization.** The compiler may build the value directly in the variable when the result
  is the same program: the right-hand side does not name the variable, contains no exit, and the type is
  plain data. No temporary exists then, so W5 has nothing to wipe.

What follows from the order, without a further rule:

- `p = .{ .x = p.y, .y = p.x }`, `a, b = .{ b, a }` and `x, y = .{ move y, move x }` are swaps.
- If the right-hand side leaves through `try`, `break` or `return`, the variable is untouched, including its
  ownership state.
- `x = next(&x)` is accepted when the result does not borrow from `x`: the borrow ends with the call.

## 5. Uses by name, loans and exclusivity

One sentence: **a variable, or a part of it, cannot be assigned while a pointer to it can still be used.**

- **X1.** Every variable is a place for the checker, whatever its type. Its fields are places inside it.
  Elements are not places (P5).
- **X2. Use by name.** Outside the commit, every mention of a variable that needs an address yields a
  pointer of type `&T` or `[]T`. This covers reads (`x.f`, `x[i]`), `&x`, `&x.f`, `&x[i]`, `x[a..b]`, the
  coercion of `&x` to a slice, a method receiver, and a pointer capture. The checker handles such a pointer
  exactly as it handles the binding pointer of a constant today (`Check.zig:3010-3047`), with one
  difference. Spelled out, so that each part can be tested:
  1. **It names the variable's place** (`aliases`; `ptr_place` for a field). Use after move, a missing
     part, and the place of a field are decided against the variable.
  2. **A move by name goes through it** (`owned_slot_ptrs`): `move x.f`, and a by-value receiver as in
     `buf.append(b)`. A move through a pointer that came from elsewhere (a parameter, a call result, a load
     from memory) stays the error it is today.
  3. **It carries the loans of what is stored in the variable**, as its own origin and as the origin of
     what it points to (`local_slot_root`, `slot_origins`). A helper that returns something from behind its
     argument keeps those loans.
  4. **It carries a loan on the place it points to.** Through an element step, that is the array.
  5. **The difference: it is never exempt from the loan check** (`binding_ptrs`).

  The implementation is one code path with the constant's, not a second handler that repeats a list. A
  duty that the list forgets is then not forgotten in the code.
- **X3.** An assignment to a place `P` is rejected when
  - (a) a value that carries a loan overlapping `P` may still be used after the assignment; or
  - (b) the assigned value carries a loan overlapping `P`.

  Two places overlap when they are the same or one is inside the other. "May still be used" is the
  checker's existing notion: on some path, by a destructor that still runs, in a later iteration of a loop,
  or by a task until its scope has ended.
- **X4.** Loans travel as they do today: through calls according to `region(...)` annotations and inferred
  summaries, into aggregates, and into variables. A variable carries the loans of every value that was
  assigned to it, for as long as it is used (`Check.zig:2458`). This is sound and loses precision: after
  `s = &b`, an earlier `s = &a` still blocks assignments to `a`. Stage B can refine it.
- **X5.** A value assigned to a variable must be valid where the variable was declared: it must not borrow
  from a local of a deeper block or from a region that was not open at the declaration, and it must not
  hold a task handle of an inner scope. This is the existing check at `Check.zig:2445`, on the checker's
  existing depth. Two things make it hold in every build:
  1. Sema keeps the AIR block of every source block that declares a named run-time local, whether or not
     the module is stripped (stage A0). Today it does so only when debug information is produced
     (`Sema.zig:6005`, `6028`, `5546`). The checker then sees the same nesting in every build.
  2. **B1, a requirement on every backend:** the storage of a local stays valid until its function returns.
     It is true today for the three backends I read (section 12). It is what makes a pointer to an unnamed
     temporary of an elided block harmless, and it is what the `dereferenceable` attribute on safe
     references already assumes (`llvm.zig:3960-3968`). A local in a loop body is written again in the next
     round; that case is covered by the depth of the loop, which is never elided.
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
```

Programs that they accept: `inspect(&x); x += 1;`. `buf = try buf.append(b);` (X2.2: the receiver is a move
by name). With `const name: []u8 = &pair.a;` alive, `pair.b += 1` (X2.1: the loan is on the field).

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
- **O2. Re-initialization and flags.** A commit to an owned place makes the place `initialized` and whole
  in the checker, whatever the stored value is, also a constant such as `null` (`Check.zig:2492` skips
  that case today). A drop flag is set exactly when its place has been moved out since it last got a value.
  A move sets it. It is cleared where the place gets a value: at the instruction that creates the place,
  and at every commit to the place or to a place that contains it. A commit to a part does not touch the
  flag of the whole (this matters from stage B on).

  The first of the two clearing points is missing in the compiler today, and the flag of a local that is
  declared in a loop body can stay set into the next round (review N2). It is fixed in stage A0, before any
  variable depends on it. The flag must not be cleared at a drop marker that the checker removes: such a
  marker can belong to a second name of a place that stays in scope.
- **O3.** The destructor of the old value runs while the new value exists. The new value therefore cannot
  borrow from the old one: the existing check on destroying a borrowed value rejects it, and so does X3b.
- **O4.** `move x.f` is allowed where it is today: for a struct without its own destructor, whose owned
  fields have one drop marker each (`emitGigDropImpl`). It leaves `x` without a part. In stage A only an
  assignment to the whole variable makes it complete again; its markers destroy the parts that are left. A
  field of a variable that was moved as a whole cannot be read or assigned: this is the existing check
  (`Check.zig:1682-1703`), reached through X2.1.
- **O5.** `tail return` is unchanged: a variable that still owns a value blocks it.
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
  (X2.4) or through a variable or constant that holds the pointer (X2.3, X4). G6 then holds for the same
  reason as today: nothing a task can reach can change.
- **C2 (stage B).** C1 is lifted. X3a applies with the rule that the arguments of a `spawn` are in use until
  the scope has ended (`Check.zig:1132-1136`; the end of the scope is registered before any `defer` of the
  body, `AstGen.zig:1454-1464`). A variable declared outside the scope can then be read by its tasks, cannot
  be assigned inside the scope after the first `spawn`, and can be assigned again after it. From here on
  race freedom rests on X2.3 being complete, which is why it comes second.
- **C3.** Unchanged in both stages: a variable declared inside a scope cannot be borrowed by a task of that
  scope (`Check.zig:2787`), and a task handle cannot be assigned to a variable that outlives the scope (X5).

## 9. Relation to proposal 1

| Proposal 1 (revised) | With this proposal |
|---|---|
| F3 fold, F4 scan, F5 `while` with state, stages 2a and 2b | Dropped. A variable expresses them, and both designs claim `: (...)` after a loop header. |
| F1 array-producing `for`, F2 spread | Kept. An array of owned elements cannot be built in a variable without a dummy value. |
| F6 `join` of several handles, F7 `with` order, F8–F10 | Kept, independent. F7 gains weight: `with` is how an owned field is replaced (P4). |
| F11 `wipe_on_drop` | Kept, with W5: the temporary of step 2 of an assignment to such a variable is wiped after the commit. The compiler creates it and knows when it ends. A4 avoids the temporary where it applies. |
| Stage 0, item 1 (guard the `std.mem` array helpers) | Still needed. With a variable, `arrayWith` and `arrayFromSlice` become safe for plain element types; owned element types wait for F1. |

## 10. Not included, and open decisions

| Not included | Reason |
|---|---|
| V6 of v1, the `defer` rule | Not a safety rule; forbids `errdefer` rollback counters. |
| A union payload, an optional payload or `.?` as a place step | The tag check would have to be part of the commit, which could then fail (A3). Assign the whole value. Stage B. |
| Storing an owned value into a part of a variable | Needs field re-initialization and un-parting in the checker. Use `with`. Stage B. |
| Tasks borrowing a variable | C1. Stage B. |
| Replacing a variable's origin on assignment | Precision only (X4). Stage B. |
| A mutable pointer of any kind in safe code | R1. |
| `var` at container level, as a parameter, field or capture | G2, G3. |
| `gig_var_end`, source depth in `slot_env` (v3) | X5 keeps one scale. `gig_var_end` is sound for variables; it does not cover a borrowed constant. |
| `must_consume` and `deinit` as conditions of P3 (v3) | They would make assignment stricter than a struct literal of the same type. See D1. |

Decisions for the maintainers. None blocks stage A.

- **D1. One boundary for literals, `with` and assignment.** Today a literal is guarded by
  `gigRequireSafeContainerInit`, and `with` additionally by a transitive raw-pointer test outside the
  defining file (`Sema.zig:36708-36716`). P3 uses the literal predicate. Either `with` is relaxed to it
  (then all three agree), or types with a destructor are closed outside their file for all three (option E
  of the second review). The second is a change to today's language and wants its own measurement.
- **D2. A raw mutable pointer to a variable in `unsafe` code** without `@constCast`: an ergonomics question
  for `unsafe`, not a safety question (first review, section 7).

## 11. Implementation

The rules above are the specification. This section is one way to implement them. It is ordered so that the
repairs to existing mechanisms come first and can be tested before the language changes.

### Stage A0: groundwork (no language change)

1. **`lib/std` handles** (R-G1). Add `pub const unsafe_init = true;` to `std.fs.File`, `std.fs.Dir` and
   `std.process.Child`, and give the literals inside `lib/std` that build them an `unsafe`. Search for
   other types that store an OS handle; the three are complete for `must_consume` types only.
2. **L1, L2** for `.loop` (`Check.zig:3575`) and `.loop_switch_br` (`Check.zig:3456`): iterate on the joined
   state until `mergeChanged` reports no change; a limit ends in an error.
3. **L3**: keep the state transitions of `gig_drop` in the pass; move marker removal (`Check.zig:2621`), the
   conditional rewrite and flag allocation behind `checkBody`.
4. **L4**: record the active regions at loop entry and compare at `repeat`.
5. **O2, flags** (N2): hand lowering, for each flag, the instruction that creates its place, and clear the
   flag there. `Flags` gets one table for "clear here"; stage A adds the commits to the same table.
6. **X5, block structure** (N3): set `need_debug_scope` for a named run-time local before the test for a
   stripped module in `addDbgVar`, or by an equivalent change.

Today's test suite is the oracle for items 2 to 4: it must accept and reject the same programs. Item 1
rejects forged handles. Item 5 changes the output of programs that skip a destructor today. Item 6 makes a
stripped build reject what a build with debug information rejects today.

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
     they apply.
   - A marker after the initializer of a `var`. Stores before it initialize; stores after it are
     assignments.
   - A drop scope for a variable that may own a value, reading through the slot.
3. **Sema.** Record variable slots where `alloc_mut` and `alloc_inferred_mut` are analysed, and the commit
   stores with their place. Lower the new pointer instruction so that it is never folded to a
   comptime-known constant. Enforce P2, P3 and P4 when the commit is analysed.
4. **Checker.** A variable slot is a place (X1). The new pointer takes the branch of the binding pointer
   and skips `binding_ptrs` (X2). At a commit: X3a with the place from the recorded path, X3b on the origin
   of the value, the check that the variable is not moved for a commit to a part (O4), then the existing
   store handling with unconditional re-initialization (O2). A store into a variable slot after its marker
   that is not a recorded commit is an internal compiler error. C1 at `gig_spawn`.
5. **Lowering.** Clear flags at commit stores (O2), through the table of stage A0, item 5.

### Stage B: relaxations, each with its own tests

C2; owned values in fields and array elements; payload steps; replacement of origins on whole assignment.

## 12. Assumed, not verified

Nothing was run. These points carry the argument and should be the first tests.

1. **The loan tracking is complete for plain data.** X2 puts every variable into machinery that was audited
   for owned values. R-G2 and N1 are two gaps of this kind that reading found; a test campaign like the
   earlier audits is the only way to find the rest. This is the main risk of stage A.
2. **N2 is real.** The program of the second review, section 3, decides it. If it is not, stage A0, item 5
   reduces to the commits.
3. **B1 holds on every shipped backend.** I read three: LLVM (no lifetime markers are emitted), C (locals
   are not reused, `c.zig:3296`), x86_64 (`freeValue` does not release stack slots). The others are not
   read.
4. **Every named run-time local is declared in a block that reaches Sema as a GIR block.** I checked
   unlabeled blocks (`AstGen.zig:2839-2860`); labeled blocks and loop bodies I assume.
5. **A load copies.** True in the LLVM backend (`FuncGen.zig:6755-6785`) and the C backend
   (`c.zig:3372-3425`). If a backend returned a pointer into the variable instead of a copy, a value read
   before an assignment could change afterwards.
6. **The attributes that the LLVM backend emits stay true**: `readonly` on `&T` parameters, `noalias` on
   `unique` and `frozen` pointer parameters, `dereferenceable` on safe references (`llvm.zig:3945-3982`). I
   see no conflict: no callee writes through `&T`, and X5 with B1 keeps references valid.
7. From v2, reported as verified by the response and not re-checked by me: the type of a place is known
   without evaluating its index expressions; bounds checks cannot be switched off in safe code; `for` and
   `switch` value captures work on a copy; a pointer to `comptime var` memory cannot reach run time.
8. **Stage A0, items 2 to 4, change no verdict** on today's suite.

## 13. Tests that each stage owes

Every program in the right column runs on the LLVM backend, with `-ofmt=c`, stripped and not stripped.

| Stage | Must be rejected | Must run correctly |
|---|---|---|
| A0 | a region escape through a rotation of 17 borrow variables, in a `while` loop and in a labeled `switch`; `std.fs.File{ .handle = 0 }` in safe code; `const p = blk: { const inner: u32 = f(); break :blk &inner; };` in a stripped build | the existing suite; the loop of N2 destroys all three values |
| A, declarations | `var` at container level, as parameter; no initializer; never assigned; access from a nested container | typed and inferred `var`; `comptime var`; declarations in a destructuring; the `errdefer` rollback |
| A, places | `s.len = n`; `p.* = v`; `sl[i] = v` on a slice; `u.a = v` on a union; `opt.? = v`; `f.handle = 0` on a `File`; a field of an `unsafe_init` type; a field of a type with a raw pointer field outside its file; a field of a `frozen` variable; an owned field | `state.grid[r][c] ^= m`; `conn.bytes_sent += n` where `Conn` holds an `Allocator` and has a destructor |
| A, order | | `a, b = .{ b, a }`; `x, y = .{ move y, move x }`; `p = .{ .x = p.y, .y = p.x }`; a failing `try` on the right leaves the variable and its ownership unchanged; `x += blk: { x = 5; break :blk 1; }` has the documented result; index expressions run once |
| A, use by name | read of a field, a borrow, and a method call on a moved variable (X2.1); a move through `&T` that came from a call; the five programs of section 5; a pointer capture followed by an assignment to the array; a borrow stored in an outer variable and its source assigned in the next iteration; `outer = &inner` for an inner `var` and an inner `const`, stripped and not | `inspect(&x); x += 1;`; `x = next(&x)`; `pair.b += 1` under a live `&pair.a`; `move x.f` and a by-value receiver on a variable (X2.2); the shrinking-slice loop |
| A, owned | overwrite of a `must_consume` variable, straight and in a loop; move in a loop without assignment before the back-edge; `tail return` with an owning variable; a new value that borrows the old one | `buf = try buf.append(x)` in a loop, no leak and no double free on both outcomes; the loop of review O1 destroys every value once; `if (c) close(move opt); opt = null;` then scope end; a variable declared in a loop body, moved on one exit and conditionally on another (N2 for `var`); a `wipe_on_drop` assignment leaves no copy |
| A, concurrency | `spawn f(&x)` for a variable: direct, through a constant, through a struct, through a call result, and through a helper that returns from behind `&outer`; a variable inside the scope borrowed by its task; a handle assigned to an outer variable | a variable copied into a task; a variable moved into a task and assigned again afterwards; tasks reading a constant that a function built with `var` |
| B, C2 | assignment after `spawn` and before the scope ends, also from a `defer` inside the scope body; the helper case of the row above, with `inner` assigned inside the scope | assignment before the scope and after it |

## 14. Estimate

| Part | Risk to memory safety or structured concurrency |
|---|---|
| Stage A0 | Low. It makes existing analysis stricter and repairs two existing mechanisms. Items 5 and 6 change behaviour that tests can pin down first. |
| Stage A, frontend (R1, R2) | Low. The mutable pointer has one producer and one consumer. The risk is a wrong lowering of A1 that is still a legal program with another meaning. |
| Stage A, checker (X1–X3) | Medium. Plain data enters the loan analysis for the first time (assumption 1). Two rounds of review each found a missing duty of the same pointer; X2 now reuses the existing branch, and it should still get an adversarial test round. |
| Stage A, concurrency | Low. C1 keeps today's argument and depends on X2 only. |
| Stage B, C2 | Medium. Race freedom then depends on X3 and on liveness across the scope. |
| Stage B, owned parts | Medium. New state transitions in the checker (re-initialization of a part). |

Stage A alone covers every example of v1: the builder and hasher chains, the carry scan, the cancelable
scalar multiplication, `arrayWith` for plain element types, and the shrinking-slice parser loop.
