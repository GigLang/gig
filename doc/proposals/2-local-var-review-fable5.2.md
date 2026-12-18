# Review of proposal 2: exclusive local `var`

| | |
|---|---|
| Reviews | [2-local-var.md](2-local-var.md) (Gemini 4 Carbon, 2026-12-18) |
| Author | Claude Fable 5.2 |
| Date | 2026-12-18 |
| Compiler state | `c79effb9` |
| Evidence | Reading of the sources only. Nothing was compiled or run. Section 8 says what that means for each finding. |
| Revision | [2-local-var-revised-fable5.2.md](2-local-var-revised-fable5.2.md) |

## 1. Verdict

The direction is right. A local variable that no pointer can mutate keeps the two properties that matter
most: a call cannot change the caller's state, and a shared reference never sees its target change. The
proposal also finds real problems before they bite (result-location aliasing, drop flags after a
re-initialization, the two-pass loop check), and its source references are accurate: I checked about
twenty-five of them against `c79effb9` and all point at the code they describe.

It is not safe as written. The rule everything rests on, "no live borrow overlaps a mutated place" (B2), has
three holes in the form the proposal gives it, and each one is reachable from ordinary code:

1. a plain `&x` is not counted as a borrow by the existing check (M1);
2. a store through an array element and then a field is checked against a place that overlaps nothing (M2);
3. the value that is being stored is not checked against the place it is stored into (M3; whether the plan
   catches this depends on an order of two steps that it leaves open).

M1 breaks the concurrency claim directly: a task can read a variable while its parent writes it. M2 and M3
each give a pointer into a union payload that has been replaced, which is a wild read.

Two further findings concern loops. The fixed point that the proposal asks for is needed, but the one it
points to as already existing stops after 16 rounds and continues without an error (M4). And the checker
removes destructor markers while it is still iterating, so a loop can lose a destructor call (O1).

All of these have small fixes, and the fixes make the design simpler, not larger. The revision applies them.
My recommendation is to adopt the revised form in two stages, with the checker groundwork first, because that
part can be tested against today's test suite before `var` exists.

### Findings at a glance

| # | Finding | Effect | Severity |
|---|---|---|---|
| M1 | `&x` is exempt from the live-borrow check | `&T` sees a change; data race through `spawn` | blocking |
| M2 | Place of `arr[i].f = v` is not linked to `arr` | mutation under a live borrow; wild read with a union | blocking |
| M3 | The stored value is not checked against its destination | self-referential union; out-of-bounds read | blocking |
| M4 | Labeled-switch fixed point gives up silently after 16 rounds | region escape through a long rotation | blocking |
| M5 | Only `&x` is made const; other paths reach the mutable pointer | rule V3 depends on every user of `.ref` | blocking |
| M6 | Evaluation order is fixed for `x = e` only | `a, b = .{ b, a }` is not a swap; owned value overwritten | high |
| O1 | Drop markers are erased before the loop analysis has converged | leak; a `must_consume` value is lost without an error | high |
| O2 | Re-initializing a moved-out field is under-specified | new value leaks, or false "moved" errors | medium |
| C1 | "No new concurrency rule is needed" rests on M1 and M2 | see M1 | blocking |
| E1 | Rule V6 (`defer`) is not a safety rule and forbids `errdefer` rollback | ergonomics | design |
| E2 | Rules I1–I4 are four special cases of two general rules | size of the rule set | design |

## 2. What the proposal gets right

- **The boundary.** `&x` is `&T`, parameters and captures stay immutable, no `var` at container level. Rule
  G2 ("a call can never mutate `x`") survives unchanged, and it is the rule that keeps reasoning local.
- **B3, result-location aliasing.** `AstGen.assign` passes the variable's own address into the right-hand
  side (`AstGen.zig:3721-3725`). `p = .{ .x = p.y, .y = p.x }` would read a half-written `p`. Evaluating the
  right-hand side to a value first is the correct fix.
- **O3, drop flags.** Today a flag is only ever set at a `move` (`Lower.zig:328`), because a place is never
  re-initialized. The proposal sees that a store must clear it.
- **L3, the loop check.** `.loop` runs the body twice and starts the second run from the back-edge state
  (`Check.zig:3575-3596`). For origins that is not enough once a variable can carry a borrow from one
  iteration to the next. The proposal says so and asks for a fixed point.
- **L2 needs less than the proposal fears.** For place states alone (`initialized`, `moved`, `maybe_moved`)
  two passes stay sufficient with `var`. No operation copies the state of one place to another: a move
  requires its source to be initialized and fails otherwise. So the effect of one loop body on each place is
  "unchanged", "moved" or "initialized", joined over the paths, and applying it twice gives the same state as
  applying it once. Only origins need more rounds.
- **I1.** `s.len = n` on a slice variable would defeat bounds checks. It has to be excluded.
- **B5.** The store check against the declaration environment of the slot (`Check.zig:2445-2453`) exists and
  does what the proposal says.
- **Keyword.** `var` does not occur as an identifier in `lib/std` (the word appears only in path strings
  such as `"/var/lib"`).

## 3. Memory safety

### M1. A plain `&x` is not a borrow for the existing check

The proposal lowers `&x` on a variable to `make_ptr_const` of its slot (stage 1, "critical fix #1"). Sema
turns that into a `ptr_cast` of the `alloc` with the same child type (`Sema.zig:3880-3889`). The checker
recognises exactly this shape as the binding's own pointer and puts it into `binding_ptrs`
(`Check.zig:3010-3014`). `checkNoLiveBorrow` skips every holder in that set (`Check.zig:1748`).

For constants the exemption is sound, for a reason that does not carry over. Every use of a constant goes
through that pointer, and a use after a move is caught at the use, because the pointer resolves to the moved
place (`checkNotMoved`). A mutation leaves the place initialized, so there is nothing to catch at the use.

```gig
var x: u32 = 1;
const p = &x;          // ptr_cast of the slot: a "binding pointer"
x += 1;                // the only holder of the loan is skipped: accepted
return p.*;            // 2, read through a `&u32` whose target changed
```

This is the first "must be rejected" case of the proposal's own test matrix. It also holds for stage 2 of
the plan: the plan makes `isTrackedPlace` true for variables, so the loan is recorded, and then the holder
that carries it is skipped.

A borrow that passes through another instruction is seen: `&x.f`, `x[a..b]`, a coercion to a slice, a call
that returns a borrow. The three existing move tests that I read all borrow through `asSlice()` or a field,
so they do not exercise the exemption.

**Fix.** A borrow of a variable is its own instruction and is never a binding pointer. The name of a
variable refers to the slot directly, so there is no pointer that stands for "the binding" and nothing to
exempt.

### M2. A store through an element and then a field is checked against an orphan place

The plan computes the mutated place as `c.ptr_place.get(dst_idx) orelse slot_root`. For `pts[0].x = v` the
destination is a field pointer whose parent is an element pointer. The field place is created with the
*place of the element pointer* as parent (`Check.zig:2915`), and an element pointer has no place of its own:
`ptr_elem_ptr` records neither `ptr_place` nor an alias (`Check.zig:3055`), so its place is the instruction
itself, with no parent. `placesOverlap` walks up from the field place, reaches that instruction, and stops.
A loan on `pts` is never met.

```gig
const Pt = struct { x: u32, y: u32 };
var pts: [2]Pt = .{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 } };
const view: []Pt = &pts;      // loan on `pts`
pts[0].x = 9;                 // place: field `x` of an element pointer; overlaps nothing; accepted
return view[0].x;             // 9
```

Borrows in the other direction are fine, because a pointer derived through an element inherits the loan on
the array from its parent's origin. Only the place of the *store* is wrong. With a union inside the element
this is a wild read:

```gig
const U = union(enum) { a: struct { p: &[4096]u8 }, b: usize };
var slots: [1]struct { u: U } = .{.{ .u = .{ .a = .{ .p = &page } } }};
const inner: &&[4096]u8 = &slots[0].u.a.p;     // loan on `slots`
slots[0].u = .{ .b = 0x41414141 };             // orphan place: accepted
return inner.*.*[0];                           // reads through 0x41414141
```

The proposal's test `state.grid[r][c] ^= mask` does not show this, because its last step is an element and
the place falls back to the root.

**Fix.** The place of an assignment is the variable followed by its leading field steps. The first element
step ends it: an element is not a place, the array is. The frontend knows the path and should hand it to the
checker, which then does not have to reconstruct it from pointer instructions.

### M3. The value that is stored is not checked against its destination

B2 asks whether a borrow is live *after* the store. The value being stored is consumed by the store, so as
an instruction it is dead afterwards. If it borrows from the variable it is stored into, the variable now
holds a pointer into its own old content:

```gig
const U = union(enum) { a: struct { p: &[4096]u8 }, b: &&[4096]u8 };
var u: U = .{ .a = .{ .p = &page } };
u = .{ .b = &u.a.p };          // the new value points at the bytes it replaces
return u.b.*.*[4000];          // `u.b.*` is now the address of `u`'s own payload, read as `&[4096]u8`
```

After the store, the payload of `u` holds its own address. `u.b.*` loads that address as a `&[4096]u8`, and
the index reads 4000 bytes past a variable of pointer size.

Whether the plan catches this depends on an order it does not state. The existing store handler merges the
value's origin into the slot (`Check.zig:2458`); if the new check runs after that merge and the variable is
used later, the slot itself is a live holder of a loan on itself and the store is rejected. If the check runs
before the merge, it is accepted. B3 item 2 suggests the author expects such borrows to be gone ("any
temporary borrow `&x` inside `rhs` dies before the store"), which is true only when the borrow does not flow
into the result.

**Fix.** State it as a rule: an assignment is rejected when the assigned value carries a loan that overlaps
the destination.

### M4. The labeled-switch fixed point stops after 16 rounds and continues

L3 calls the handling of `.loop_switch_br` an existing fixed point and proposes the same for `.loop`. That
loop is `while (iter < 16)` (`Check.zig:3456`). When the state still changes in round 16 the loop ends, the
state from before the switch is adopted, and checking continues. There is no error.

Today, as far as I can see, a round can only bring in what the dispatch operand carries, so 16 is far more
than is needed. With
variables, one round moves an origin by one assignment. A rotation through 17 slice variables
(`v16 = v15; ... v1 = v0; v0 = r.alloc(...)`) inside a `continue :sw` loop needs 17 rounds before the region
origin reaches a variable that outlives the region. The same program in a `while` loop is covered by the
proposal's new fixed point; in a labeled switch it is not.

**Fix.** One rule for both loop forms: iterate until nothing changes. If an implementation limit is kept, it
must end in a compile error.

### M5. Only `&x` is made const

Rule V3 says that the mutable slot pointer "cannot be bound, passed, or returned". The plan enforces it at
two points: the default of `.address_of` and the `.ref_const` arm of `localVarRef`. But the arm that returns
the slot pointer is shared by `.ref`, `.ref_const` and `.ref_coerced_ty` (`AstGen.zig:8699`), and `.ref` is
what pointer captures request (`if (opt) |*p|` at `AstGen.zig:6610`, `while` at 6875, `switch` at 7721,
`for` at 7181 onward), and what several other forms request for their operand.

I did not follow each of these through Sema, so I do not claim that a particular one hands out a usable
mutable pointer. The point is structural: V3 holds only if every present and future user of `.ref` is
patched. It should hold by construction.

**Fix.** Invert the default. `localVarRef` returns the slot pointer for one result location that only
`lvalExpr` produces, and a const borrow for everything else.

There is a second reason not to reuse `make_ptr_const`. To Sema that instruction means "this slot is
finished and immutable", which is the basis of treating a constant's slot as known at compile time. A borrow
of a variable should be an instruction with its own meaning.

### M6. The evaluation order is fixed for one form only

B3 changes `assign`. Three other forms have the same problem.

- **Destructuring.** With a tuple literal on the right, each element is written into its destination as it
  is evaluated (`AstGen.zig:1990-1997`). `a, b = .{ b, a }` leaves both equal to the old `b`. With owned
  values, `x, y = .{ move y, move x }` overwrites `x` before `move x` reads it. The proposal lists
  destructuring assignment as a feature and does not give it an order.
- **Compound assignment.** `assignOp` computes the place pointer and loads the old value before the
  right-hand side runs (`AstGen.zig:4022-4051`). The right-hand side can be a block that assigns to the same
  variable.
- **Plain assignment to a part.** `lvalExpr` runs before the right-hand side (`AstGen.zig:3721`), so a
  pointer into the variable exists while user code runs.

With I4 (a union payload as a place) the last two give a pointer into a payload whose tag was checked before
the right-hand side replaced the union:

```gig
u.a.n += blk: { u = .{ .b = 1 }; break :blk 1; };
```

As far as I can see this is rejected under the plan, but for an incidental reason: the compiler's own place
pointer counts as a borrow (`Type.containsBorrow` is true for it, `Type.zig:369`), it is still needed by the
final store, and so the inner assignment fails with a message about a shared borrow that the user never
wrote. A language rule should not depend on that.

**Fix.** One order for every assignment: index expressions, then the right-hand side as a value, then all
stores, with no user code between the resolution of a place and its store. The stale pointer then cannot
exist, and the swap works.

## 4. Structured concurrency

### C1. The concurrency claim rests on M1 and M2

B4 says that no new rule is needed. Its two cases check out against the source:

- a variable declared inside the scope cannot be borrowed by a task of that scope (`Check.zig:2787`);
- the arguments of every `spawn` are kept live until `gig_scope_end` (`Check.zig:1132-1136`).

What changes is the kind of guarantee. Today a task may borrow `&T` when `T` is frozen, or is not owned and
passes the `Sync` check (`gigValidateSend`, `Sema.zig:37142-37155`), and that is race-free *by construction*:
nothing that such a reference can point to can change. With variables it is race-free *by analysis*: it holds
as long as every store is checked, every borrow is a holder, and the liveness of spawn arguments is right. M1
is a direct counter-example:

```gig
fn first(t: &[4]u64) u64 { return t[0]; }

var table: [4]u64 = .{ 1, 2, 3, 4 };
return scope(io) blk: {
    const t = spawn first(&table);     // argument: the binding pointer of M1
    table[0] = 9;                      // accepted; the task may be reading
    break :blk join t;
};
```

The proposal's own example passes `&table` in the same way. With a slice or a union in the variable, the
task can read a pointer and a length that do not belong together.

**Recommendation.** Fix M1 and M2, and in the first stage keep the guarantee structural as well: a `spawn`
argument must not carry a loan on a variable. A task then borrows only what it can borrow today. The cost is
a `const` copy, or building the data in a function, in the rare case where a task needs to read something
that was built with `var`. The rule is checked at the `spawn`. It needs loans to be recorded (M1), but it
does not depend on liveness or on every store being found. It can be lifted in a second stage, after the
exclusivity rule has had an adversarial test round of its own.

### C2. A case to add to the tests

A `defer` inside a scope body runs before the scope drains. `defer x += 1;` after a task has borrowed `x`
therefore writes while the task may still run. The liveness rule covers it: the spawn arguments are live
until `gig_scope_end`, and that marker is registered before the body, so it runs after the body's deferred
code (`AstGen.zig:1454-1464`). It is the kind of ordering that should have a test.

## 5. Ownership and destructors

### O1. Drop markers are erased before the analysis has converged

When the checker reaches a `gig_drop` whose place is moved on the current path, it erases the marker on the
spot (`Check.zig:2621`). That is a change to the program, made from the state of one visit. A loop body is
visited more than once, and with re-initialization the state of a later visit can need the drop:

```gig
var buf = Buf.init(alloc);
consume(move buf);                 // moved before the loop
while (more()) {
    buf = Buf.init(alloc);         // drop of the old value: first visit sees `moved`, marker erased
    use(&buf);
}                                  // back-edge: `buf` is owned
```

On the second visit the place is owned (or `maybe_moved` with the proposed fixed point), and the marker is
no longer there. Every `Buf` but the last is overwritten without its destructor. If `Buf` is `must_consume`,
the error that the second visit should report is lost with the marker, so a linear value is discarded
silently. Rule G5 does not hold for this program.

The proposal describes the erasure as the mechanism that makes `buf = try buf.append(b)` free (O2). For that
idiom it is fine, because the place is moved on every visit.

**Fix.** While iterating, the checker only records what each marker saw. It erases, converts to a
conditional drop, and assigns flags once, after the function is done, from the join of all visits.

### O2. Re-initializing a moved-out field

O4 lets `s.f = new_f` make a parted struct whole again. Two things are missing for that.

- The store handler marks `dst_idx` as initialized (`Check.zig:2496-2497`). For a field that is the pointer
  instruction of this statement, not the canonical field place (`ptr_place`). If the field was projected
  before, the canonical place stays `moved`: the scope-exit drop of the field is erased and the new value
  leaks, and a later read reports a move that is no longer true.
- Nothing clears `parted` on the enclosing value.

O4 already offers the simpler alternative (replace the whole struct). I would take it for the first stage and
go one step further: no store of an owned value into a part of a variable at all. An owned field is replaced
with `with`, which exists for this. Every example in the proposal already has that shape: parts are written
for plain data (`limbs[k] = ...`), owned values are replaced whole (`out = try out.appendSlice(...)`).

### O3. Smaller points

- A store of a value that is not an instruction does not re-initialize the place (`Check.zig:2492`). After
  `consume(move conn); conn = null;` an optional variable would still count as moved. This is conservative,
  but it will be met early.
- F11 rule W4. With B3 the new value is built in a temporary and then copied into the variable. For a
  `wipe_on_drop` type that temporary is one more unwiped copy per assignment, in exactly the code (hash and
  scalar state) that the proposal is motivated by. The compiler creates the temporary and knows when it
  dies, so it can wipe it. W4 as written does not ask for that.

## 6. Elegance

### E1. Rule V6 should go

V6 forbids mutating a variable after a `defer` has mentioned it. It protects against a refactoring mistake;
it is not needed for memory safety, because the deferred code is ordinary code at the exit and is checked
there. And it forbids the pattern that `var` with `errdefer` exists for:

```gig
var done: usize = 0;
errdefer for (0..done) |i| undo(i);
while (done < n) : (done += 1) try step(done);
```

A deferred statement reads a variable when it runs. That is one sentence, it is what Zig does, and it needs
no scope analysis in AstGen.

### E2. I1–I4 are two rules

- **Which paths can be assigned to.** If a place is a variable followed by struct fields and array elements,
  then `s.len`, `s.ptr`, `p.*`, `opt.?` and a union payload are simply not places. I1 and most of I4 need no
  rule of their own, and the runtime tag check of I4 is not part of the argument. A union or an optional is
  replaced as a whole, which is what a state machine does anyway.
- **Who may assign to a field.** `x.f = v` is a rebuild of `x` with one field changed. It should be allowed
  exactly where `with` and a struct literal of that type are allowed, by the same predicate
  (`gigRequireSafeContainerInit`). I2 and I3 describe that predicate a second time, and two descriptions of
  one boundary drift apart.

### E3. The rules are stated as changes to named lines

Most rules say which function gets which call. That is valuable as a plan, but a programmer cannot read the
language off it, and a reviewer cannot tell a missing case from an intended one. M1 to M3 are all cases
where the stated mechanism and the intended rule differ. The revision states each rule in terms of the
program and keeps the mechanism in a separate section.

### E4. Precision that is given up should be named

The slot origin of a variable is merged on every store and never replaced (`Check.zig:2458-2462`). A
variable that once held a borrow of `a` blocks assignments to `a` for as long as the variable is used, also
after it was pointed elsewhere. That is sound and I would keep it for the first stage, but the proposal
should say so; otherwise it will be reported as a bug.

### E5. What `var` costs

The proposal presents `var` as a pure gain. The price should be on record: the central guarantee moves from
"nothing can change" to "the checker proves that nothing changes while it is borrowed", for every type and
not only for owned values. The checker was not written to track plain data, and the first audit rounds found
most of their problems in this part of it. I think the price is worth paying, because the alternative is
three special loop grammars and the code is still harder to read. But it is the reason for the staging and
for C1.

### E6. Proposal 1

I agree with section 6. F3, F4 and F5 should be dropped if this is adopted, and they have to be: both
designs use `: (...)` after a loop header. F1 stays necessary for arrays of owned elements, which a variable
cannot build without a dummy value.

Two things that should be specified and tested, because Zig's answer is easy to get wrong after a change in
AstGen: `for (arr) |x|` over a variable iterates the value the array had when the loop started, and
`switch (u)` with a value capture works on a copy.

## 7. Smaller points

- `&x` with a raw pointer result type inside `unsafe`: the plan makes the `.ref_coerced_ty` path const too.
  Unsafe code then needs `@constCast` to write through a pointer to its own variable, and such a variable is
  reported as "never mutated". Not a safety problem; it needs a decision.
- `comptime var`: the checker runs on run-time functions only. At compile time the exclusivity rule is not
  enforced, and it does not need to be, because the evaluator checks every access. The proposal should say
  that this is the rule, and that a pointer to compile-time mutable memory cannot reach run time (Zig's
  rule; I did not confirm that the fork kept it).
- "Subsequent stores after the initial declaration store" needs a definition. An initializer can be many
  stores (a struct literal through a result pointer), and a declaration inside a loop runs again. A marker
  from the frontend ("this variable is now initialized") is more robust than recognising the pattern.
- The test matrix should gain: the direct `&x` case with a `&T` parameter in `spawn`; `arr[i].f = v` under a
  live slice; the self-referential union; a rotation longer than 16 in both loop forms; the loop of O1 with
  and without `must_consume`; `a, b = .{ b, a }`; a pointer capture followed by an assignment; `defer` that
  assigns inside a scope body.

## 8. What was checked, and how far

Nothing was run, as requested. Each finding is an argument from the source at `c79effb9`.

| Finding | Basis | Confidence |
|---|---|---|
| M1 | `Sema.zig:3880`, `Check.zig:3010`, `Check.zig:1748`; no other holder exists in the example | high |
| M2 | `Check.zig:2915`, `3055`, `1654`; the plan's formula for the mutated place | high for the missed overlap; the union example additionally assumes I4 accepts the borrow `&slots[0].u.a.p` |
| M3 | B2 as worded; `Check.zig:2458` | the hole exists for one of two implementation orders |
| M4 | `Check.zig:3456` and the code after the loop | high that the cap is silent; the 17-variable program is constructed, not run |
| M5 | `AstGen.zig:8699`, `6610`, `6875`, `7721` | high that the paths are shared; not traced through Sema |
| M6 | `AstGen.zig:1990`, `4022`, `3721` | high |
| O1 | `Check.zig:2621`, `3575-3596` | high |
| O2 | `Check.zig:2496` | medium: depends on which pointer instruction is the canonical one |
| C1 | follows from M1; `Sema.zig:37142` | high |

The proposal's claims that I confirmed without reservation are listed in section 2.
