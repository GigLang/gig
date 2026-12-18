# Local `var` with one door to mutation: a safety-first revision of proposal 2

| | |
|---|---|
| Revises | [2-local-var.md](2-local-var.md) (Gemini 4 Carbon) |
| Review | [2-local-var-review-fable5.2.md](2-local-var-review-fable5.2.md), findings M1–M6, O1, O2, C1, E1, E2 |
| Author | Claude Fable 5.2 |
| Date | 2026-12-18 |
| Compiler state | `c79effb9` |
| Evidence | Reading of the sources only. Nothing was compiled or run. Section 12 lists what is assumed. |

Proposal 2 brings back `var` for locals, with `=` and the compound assignment operators, and keeps `&x`
read-only. This revision keeps that surface and all five of its examples. It changes how the safety argument
is made. In proposal 2 the argument is spread over many checks that each have to find every case. Here it
rests on four mechanisms that each close a class of cases by construction, and the first stage leaves out
whatever would need more than those four.

## 1. Design rules

- **R1. One door.** The mutable address of a variable exists in one place only: inside the commit step of an
  assignment (R2). Every other mention of a variable that needs an address gets a read-only borrow. No user
  code ever holds a mutable pointer, and no rule depends on finding every place that could hand one out.
- **R2. Evaluate, then commit.** An assignment first evaluates everything it needs, to values. Then it
  writes. No user expression runs between the moment a place is located and the moment it is written.
- **R3. Every borrow of a variable is a loan.** Each expression that takes an address of a variable, or of a
  part of one, produces a new value that the checker tracks. There is no exempt form.
- **R4. The checker changes the program only after it has converged, and it fails closed.** Loop analysis
  runs to a fixed point. If it cannot finish, that is a compile error.
- **R5. Tasks see no mutable storage** (stage A). What a task can borrow is what it can borrow today.
- **R6. Owned values are replaced whole** (stage A). A part of a variable can be assigned only if the part
  is plain data.

What stays true from today's Gig, in the words of proposal 2: a shared reference never sees its target
change (G1); a call cannot mutate its arguments' storage (G2); there is no mutable state outside function
bodies (G3); every variable is initialized (G4); ownership moves only where the source says `move`, and an
owned value is destroyed exactly once (G5); tasks are free of data races (G6).

## 2. What changes against proposal 2

| Proposal 2 | This revision | Review |
|---|---|---|
| V1–V5 declarations | kept (V1–V4) | |
| V6: no mutation after a `defer` mentions the variable | removed | E1 |
| `&x` made const at two sites in AstGen | R1: const everywhere except the commit step | M5 |
| B1, B2: tracked slots, check at the store | X1–X3, with the place defined by the path (P5) | M1, M2, M3 |
| B3: right-hand side first, for `x = e` | A1: one order for every assignment form | M6 |
| B4: no concurrency rule needed | C1 in stage A, lifted in stage B | C1 |
| B5: borrow-carrying variables | kept (X4, X5) | |
| O2: drop before the store, markers erased when moved | O1, with the decision taken after convergence (L3) | O1 |
| O3: flags cleared at a store | kept (O2) | |
| O4: re-initializing a moved-out field | stage B | O2 |
| L3: fixed point for `.loop` | L1–L3, for both loop forms, without a silent limit | M4 |
| I1: `.len` and `.ptr` of a slice | follows from the definition of a place (P2) | E2 |
| I2, I3: fields of guarded containers | one rule: the predicate of struct literals and `with` (P3) | E2 |
| I4: union payload as a place | not a place; the whole value is assigned (P2); stage B | M6 |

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
  assigned as a whole (`u = .{ .other = v }`, `opt = null`).
- **P3.** A field step through a struct type is allowed where building a value of that type is allowed: the
  predicates that guard struct literals and `with` today (`gigRequireSafeContainerInit`, and the raw-pointer
  rule in `girGigUniqueUpdate`) are called for every struct type on the path. A field assignment has no
  permission rule of its own. A type that protects an invariant between its fields does so as it does today,
  with `unsafe_init` or a raw pointer field, and is then changed through its methods:
  `list = try list.append(x)`.
- **P4.** Stage A: the type of the location that the last step selects is not owned. The variable itself
  may be owned: `conn.bytes_sent += n` is fine for a `unique Conn`. An owned field is replaced with `with`.
- **P5.** For the exclusivity rule, the place of an assignment is the variable followed by its leading field
  steps. The first element step ends it: an element is not a place, the array is. The place of
  `m.rows[i].x = v` is `m.rows`.

### 3.3 Assignment

```gig
place = expr;
place op= expr;                    // every compound operator of proposal 2, section 3.2
place0, _, const c, var d = expr;  // places, discards and declarations can be mixed
while (cond) : (i += 1) body       // the continue step is an assignment or a block
```

Assignments are statements. The continue step runs after the body and on `continue`, not on `break`. It
takes the syntax slot that F3 and F5 of proposal 1 used; see section 9.

## 4. What an assignment does

- **A1. Order.**
  1. The index expressions in the places are evaluated left to right, each once, and bounds-checked.
  2. The right-hand side is evaluated to a value. Its result type is the type of the place, which is known
     without evaluating the place. The variable's storage is never the result location.
  3. Commit. For each place, left to right: when the place is a whole variable that is owned, what it
     still owns is destroyed (O1); then the value is stored.
- **A2.** `p op= e` means `p = p op e`, with the index expressions of `p` evaluated once. The read of `p`
  therefore comes before `e`, and the operator's own checks (overflow, division by zero) are part of
  step 2.
- **A3.** In stage A the commit makes no checks: they are all in steps 1 and 2. The only user code in it is
  the destructor of an old value (O1). It receives that value, has no access to the variable, and in
  stage A always precedes a store to a whole variable, so no pointer into a part exists while it runs.

What follows from the order, without a further rule:

- `p = .{ .x = p.y, .y = p.x }` and `a, b = .{ b, a }` are swaps.
- If the right-hand side leaves through `try`, `break` or `return`, the variable is untouched, including its
  ownership state.
- A right-hand side that assigns to the same variable cannot leave a stale pointer behind, because no
  pointer into the variable exists while it runs.
- `x = next(&x)` is accepted when the result does not borrow from `x`: the borrow ends with the call.

**A4. Permitted optimization.** The compiler may build the value directly in the variable when the result is
the same program: the right-hand side does not name the variable, contains no exit, and the type is plain
data. This is an optimization of step 2, not a rule.

## 5. Exclusivity

One sentence: **a variable, or a part of it, cannot be assigned while a borrow of it can still be used.**

- **X1.** Every variable is a place for the checker, whatever its type. Its fields are places inside it.
  Elements are not places (P5).
- **X2.** Every expression that needs the address of a variable or of a part of it produces a new borrow
  value of type `&T` or `[]T`, which carries a loan on that place: `&x`, `&x.f`, `&x[i]`, `x[a..b]`, a
  coercion of `&x` to a slice, a method receiver, a pointer capture (`|*e|`). By R1 there is no other way
  to get an address. A borrow through an element step carries a loan on the array.
- **X3.** An assignment to a place `P` is rejected when
  - (a) a value that carries a loan overlapping `P` may still be used after the assignment; or
  - (b) the assigned value carries a loan overlapping `P`.

  Two places overlap when they are the same or one is inside the other. "May still be used" is the
  checker's existing notion: on some path, by a destructor that still runs, in a later iteration of a loop,
  or by a task until its scope has ended.
- **X4.** Loans travel as they do today: through calls according to `region(...)` annotations and inferred
  summaries, into aggregates, and into variables. A variable carries the loans of every value that was
  assigned to it, for as long as it is used. (This is the existing merge at `Check.zig:2458`. It is sound
  and loses precision: after `s = &b`, an earlier `s = &a` still blocks assignments to `a`. Stage B can
  refine it.)
- **X5.** A value assigned to a variable must be valid where the variable was declared: it must not borrow
  from a deeper block or from a region that was not open at the declaration, and it must not hold a task
  handle of an inner scope. This is the
  existing check at `Check.zig:2445`.
- **X6.** The existing rules against moving, freezing and destroying a borrowed value are unchanged. They
  now also see the borrows of X2.

Examples that X3 rejects, and that the mechanism of proposal 2 accepts or leaves open (review M1–M3):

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
```

Sibling fields stay independent: with `const name: []u8 = &pair.a;` alive, `pair.b += 1` is accepted and
`pair.a[0] = 'P'` is rejected.

## 6. Loops

- **L1.** The checker analyses a loop until the state at its head no longer changes. The state of each new
  round is the state at loop entry joined with the states at all back-edges. This holds for `while` and
  `for` (`.loop`) and for labeled `switch` loops (`.loop_switch_br`) alike.
- **L2.** There is no limit after which checking continues. An implementation limit, if there is one, ends in
  a compile error. (The lattice is finite, so the analysis terminates; a chain of `n` variables that hand a
  borrow along needs about `n` rounds.)
- **L3.** During the rounds the checker only records. What changes the program is decided once, when the
  function is done, from the join of everything a marker saw: whether a destructor call is removed, runs
  always, or runs under a flag, and which flags exist.
- **L4.** A `scope` or `region` opened in the body must be closed at every back-edge. The check exists for
  scopes (`Check.zig:3599-3612`) and is added for regions.

What follows:

- An owned variable that is moved in the body must be assigned again on every path to the back-edge, or the
  next round reports the use of a moved value.
- A borrow that is stored in a variable outside the loop is alive in the next iteration, so X3a rejects an
  assignment to its source anywhere in the loop.
- `var rest = input; while (...) rest = rest[n..];` is accepted, and `rest` keeps the origin of `input`.

## 7. Owned variables

- **O1.** `x = e` on an owned variable: after `e` has been evaluated (it may contain `move x`), what `x`
  still owns is destroyed, then the value is stored and `x` owns again.
  - moved on every path (`buf = try buf.append(b)`): nothing is destroyed;
  - owned on every path (`buf = Buf.init(a)`): the destructor runs; for a `must_consume` type this is an
    error;
  - moved on some paths: the destructor runs under the drop flag; for `must_consume` an error.
- **O2.** A store into a variable clears the drop flag of the variable and of every place inside it. The
  flag then means "moved out" at every point, also in loops.
- **O3.** The destructor of the old value runs while the new value exists. The new value therefore cannot
  borrow from the old one: the existing check on destroying a borrowed value rejects it, and so does X3b.
- **O4.** `move x.f` is allowed as today and leaves `x` without a part. In stage A only an assignment to the
  whole variable makes it complete again; it destroys the remaining parts. A part of a variable that was
  moved, on every path or on some, cannot be assigned: this is the existing check on a field of a moved
  value.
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

  The check is made at the `spawn`, on the origin of each argument. It depends on X2 (every borrow of a
  variable carries a loan) and on nothing else: not on liveness, and not on every store being found. G6
  then holds for the same reason as today: nothing a task can reach can change.
- **C2 (stage B).** C1 is lifted. X3a applies with the rule that the arguments of a `spawn` are in use until
  the scope has ended (`Check.zig:1132`). A variable declared outside the scope can then be read by its
  tasks, cannot be assigned inside the scope after the first `spawn`, and can be assigned again after it.
  This is B4 of proposal 2. It needs X2 and P5 to be right, which is why it comes second.
- **C3.** Unchanged in both stages: a variable declared inside a scope cannot be borrowed by a task of that
  scope (`Check.zig:2787`), and a task handle cannot be assigned to a variable that outlives the scope (X5).

## 9. Relation to proposal 1

| Proposal 1 (revised) | With this proposal |
|---|---|
| F3 fold, F4 scan, F5 `while` with state, stages 2a and 2b | Dropped. A variable expresses them, and both designs claim `: (...)` after a loop header. |
| F1 array-producing `for`, F2 spread | Kept. An array of owned elements cannot be built in a variable without a dummy value. |
| F6 `join` of several handles, F7 `with` order, F8–F10 | Kept, independent. F7 gains weight: `with` is how an owned field is replaced (P4). |
| F11 `wipe_on_drop` | Kept, with one addition: the temporary of step 2 of an assignment to such a variable is wiped after the commit. The compiler creates it and knows when it ends. |
| Stage 0, item 1 (guard the `std.mem` array helpers) | Still needed. With a variable, `arrayWith` and `arrayFromSlice` become safe for plain element types; owned element types wait for F1. |

## 10. Not included, and why

| Not included | Reason |
|---|---|
| V6, the `defer` rule | Not a safety rule; forbids `errdefer` rollback counters. |
| A union payload, an optional payload or `.?` as a place step | The tag check would have to be part of the commit, which could then fail (A3). Assign the whole value. Stage B. |
| Storing an owned value into a part of a variable | Needs field re-initialization and un-parting in the checker (review O2). Use `with`. Stage B. |
| Tasks borrowing a variable | C1. Stage B. |
| Replacing a variable's origin on assignment | Precision only (X4). Stage B. |
| A mutable pointer of any kind in safe code | R1. |
| `var` at container level, as a parameter, field or capture | G2, G3. |
| A raw mutable pointer to a variable without `@constCast` | An open decision for `unsafe` code, not a safety question (review, section 7). |

## 11. Implementation

The rules above are the specification. This section is one way to implement them. It is ordered so that the
checker changes come first and can be tested before the language changes.

### Stage A0: checker groundwork (no language change)

1. **L1 for `.loop`** (`Check.zig:3575`): iterate with the joined state until `mergeChanged` reports no
   change.
2. **L2 for `.loop_switch_br`** (`Check.zig:3456`): replace the silent limit of 16 rounds.
3. **L3**: move marker erasure (`Check.zig:2621`), the rewrite to a conditional drop and flag
   allocation out of the visit. Record per marker the join of the place states it was reached with; decide
   after `checkBody` has returned for the function.
4. **L4**: record the active regions at loop entry and compare at `repeat`.

Today's test suite is the oracle for this stage: it must accept and reject the same programs. For place
states two rounds are already exact (review, section 2), so a changed verdict is a finding in itself. The
wording of a diagnostic may change.

### Stage A: the language

1. **Tokenizer, parser.** Restore `var`, the assignment operators and the `while` continue step. Reject
   `var` at container level with a Gig diagnostic. Parse the left side of an assignment as a place (P1, P2)
   and reject other forms there with a message that names the alternative.
2. **AstGen.**
   - A result location that only the commit step requests. `localVarRef` returns the slot for it and emits
     a borrow instruction for `.ref`, `.ref_const` and `.ref_coerced_ty` (R1). The borrow is a new
     instruction, not `make_ptr_const`, which tells Sema that a slot is finished.
   - `assign`, `assignOp`, the shift forms and both destructuring functions share one lowering of A1. The
     commit is one instruction per place that carries the variable, the field steps of P5, the remaining
     steps, and the value.
   - A marker after the initializer of a `var`. Stores before it initialize; stores after it are
     assignments.
   - A drop scope for a variable that may own a value, reading through the slot.
3. **Sema.** Record variable slots where `alloc_mut` and `alloc_inferred_mut` are analysed, and the commit
   stores with their place. Enforce P2, P3 and P4 when the commit is analysed.
4. **Checker.** A variable slot is a place (X1). A borrow instruction of a variable is a holder with a loan
   and is never put into `binding_ptrs` (X2). At a commit: X3a with the place from the recorded path, X3b on
   the origin of the value, then the existing store handling. A store into a variable slot after its marker
   that is not a recorded commit is an internal compiler error. C1 at `gig_spawn`.
5. **Lowering.** Clear flags at commit stores (O2).

### Stage B: relaxations, each with its own tests

C2; owned values in fields and array elements; payload steps; replacement of origins on whole assignment.

## 12. Assumed, not verified

Nothing was run. These points carry the argument and should be the first tests.

1. The loan tracking that exists for owned values is complete: every instruction that derives a pointer or a
   borrow from a slot passes the loan on. X2 extends this machinery to plain data, so a gap in it becomes a
   gap for every variable. The previous audits tested it for owned values only.
2. The type of a place can be computed without evaluating its index expressions (A1, step 2).
3. Bounds checks of element steps cannot be switched off in safe code (`@setRuntimeSafety`).
4. `for (arr) |x|` over a variable iterates a copy taken when the loop starts, and `switch (u)` with a value
   capture works on a copy. Neither matters for safety; both should be specified.
5. A pointer to `comptime var` memory cannot reach run time (Zig's rule; not confirmed for the fork).
6. No backend treats the target of a `&T` as immutable in a way that X3 does not justify. Stock Zig already
   handles mutable locals, so the risk is in what Gig added.
7. Stage A0 changes no verdict on today's suite.
8. The predicates of P3 are sufficient for field assignment. They guard construction today; an assignment
   to one field is a construction that reuses the other fields.

## 13. Tests that each stage owes

| Stage | Must be rejected | Must run correctly |
|---|---|---|
| A0 | a region escape through a rotation of 17 borrow variables, in a `while` loop and in a labeled `switch` | the whole existing suite, unchanged |
| A, declarations | `var` at container level, as parameter; no initializer; never assigned; access from a nested container | typed and inferred `var`; `comptime var`; declarations in a destructuring |
| A, places | `s.len = n`; `p.* = v`; `sl[i] = v` on a slice; `u.a = v` on a union; `opt.? = v`; a field of an `unsafe_init` type; an owned field | nested fields and elements, `state.grid[r][c] ^= m`; `conn.bytes_sent += n` on an owned struct |
| A, order | | `a, b = .{ b, a }` swaps; `p = .{ .x = p.y, .y = p.x }`; a failing `try` on the right leaves the variable and its ownership unchanged; `x += blk: { x = 5; break :blk 1; }` has the documented result; index expressions run once |
| A, exclusivity | the three programs of section 5; a pointer capture (`\|*e\|`) followed by an assignment to the array; a borrow stored in an outer variable and its source assigned in the next iteration; a value from an inner region or block assigned to an outer variable | `inspect(&x); x += 1;`; `x = next(&x)`; `pair.b += 1` under a live `&pair.a`; the shrinking-slice loop |
| A, owned | overwrite of a `must_consume` variable; move in a loop without assignment before the back-edge; `tail return` with an owning variable; a new value that borrows the old one | `buf = try buf.append(x)` in a loop, no leak and no double free on both outcomes; the loop of review O1 destroys every value once; a conditional move followed by an assignment clears the flag |
| A, concurrency | `spawn f(&x)` for a variable, direct and through a constant, a struct and a call result; a variable inside the scope borrowed by its task; a handle assigned to an outer variable | a variable copied into a task; a variable moved into a task and assigned again afterwards; tasks reading a constant that a function built with `var` |
| B, C2 | assignment after `spawn` and before the scope ends, also from a `defer` inside the scope body | assignment before the scope and after it |

## 14. Estimate

| Part | Risk to memory safety or structured concurrency |
|---|---|
| Stage A0 | Low. It makes existing analysis stricter and is tested against the existing suite. |
| Stage A, frontend (R1, R2) | Low. The mutable pointer has one producer and one consumer. The risk is a wrong lowering of A1 that is still a legal program with another meaning. |
| Stage A, checker (X1–X3) | Medium. Plain data enters the loan analysis for the first time (assumption 1). It should get an adversarial review round like the earlier audits. |
| Stage A, concurrency | Low. C1 keeps today's argument and depends on X2 only. |
| Stage B, C2 | Medium. Race freedom then depends on X3 and on liveness across the scope. |
| Stage B, owned parts | Medium. New state transitions in the checker (re-initialization of a part). |

Stage A alone covers every example of proposal 2: the builder and hasher chains, the carry scan, the
cancelable scalar multiplication, `arrayWith` for plain element types, and the shrinking-slice parser loop.
