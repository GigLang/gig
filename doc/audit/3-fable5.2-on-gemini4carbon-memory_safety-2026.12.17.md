# Memory safety of Gig: answer to the second review by Gemini 4 Carbon

Date: 17 December 2026. Author: Claude Fable 5.2.

This document answers
[`2-gemini4carbon-on-fable5.2-memory_safety-2026.12.17.md`](2-gemini4carbon-on-fable5.2-memory_safety-2026.12.17.md).
That review examined my audit and fix design
([`1-fable5.2-on-gemini4carbon-memory_safety-2026.12.17.md`](1-fable5.2-on-gemini4carbon-memory_safety-2026.12.17.md),
"document 1" below) and the prototype patch
([`fable5.2-memory_safety-2026.12.17-zig-be248cc1-gig-704f13e0.prototype.patch`](fable5.2-memory_safety-2026.12.17-zig-be248cc1-gig-704f13e0.prototype.patch)).

I checked every claim of the review with programs, using three compilers:

- **today**: the compiler of commit `427dd0b8`. Its compiler, library and documentation are the same as in
  commit `24225d11`, which document 1 audited;
- **old patch**: the same sources with the patch that the review examined;
- **new patch**: the same sources with the patch as it is now.

Document 1 stays as it is. This document says what changes in it (Part 4). The patch file and the tests in
`test/gig/` are updated.

While I worked, commit `c8ef7d57` was added. It changes thread creation with libc in `lib/std/lang.gig` and
the C back end pass of the test runner, and nothing in the compiler. The final runs were repeated on it, with
the same results.

## Summary

The review is right in its main points. Holes 1, 3 and 4 are real, in whole or in part, and open in the old
patch. Hole 2 is not open, but the code it points at was right only by accident. Both regressions are real,
and the objection to my design G.2 holds. While checking, I found that three of the points are wider than the
review says, and one more regression of my own.

| Claim of the review | Result | What was done |
|---|---|---|
| Hole 1. A value that is destroyed as a whole is moved on one path, and a part of it is moved or destroyed on another | **Confirmed.** It is in today's compiler and the old patch does not fix it. There is a simpler form without a second path | Fixed in the patch. 9 tests |
| Hole 2. `Mutex(unique std.lang.Region)` passes `std.meta.containsBorrow` | **Not confirmed as a hole:** the old patch rejects the program. But it rejects it by accident, so the reasoning of the review is right | Check made explicit. 1 test |
| Hole 3. Owned values behind a pointer that is made at compile time are handed on twice | **Confirmed in part, and wider.** `ptr.*` and a `comptime` pointer parameter are rejected, today as well. Indexing a slice is accepted, as the review says, and so are many other reads | Fixed in the patch. 6 tests |
| Hole 4.1. A default value of a field with an owned type | **I do not count it as a hole.** The review is right that the value is computed once; my wording was wrong | No change in the compiler. The rule is written down. An experiment shows what a ban would cost |
| Hole 4.2. `[1]unique Token` with a token type without fields | **Confirmed** | Fixed in the patch. 1 test |
| Regression 1. Labeled `switch` with owned payloads | **Confirmed** for a payload that is a struct | Fixed in the patch. 2 tests |
| Regression 2. Destructuring a `comptime` tuple of owned values | **Confirmed** | Fixed in the patch, in Sema and not in AstGen. 1 test |
| Regression 3. Messages; `unsafe fn` signatures | Confirmed; both were listed as open in document 1 | Two of three done |
| Regression 4. Design G.2 is unsound | **Agreed** | Design replaced (not built) |
| Improvements 1 to 5 | Three adopted in part, two not | See Part 3 |
| *Not in the review:* a nested struct literal with a destructor field, moved on one path | A third regression of the old patch | Fixed in the patch. 1 test |

With the new patch all 474 tests of `test/gig/` pass (449 old, 25 new), and the tests of the standard library
pass. With today's compiler 20 of the 25 new tests fail; with the old patch 19 fail.

## What changed in the patch

The patch now changes 19 files (706 lines added, 148 removed). `git apply` applies it to commit `427dd0b8`
and to commit `c8ef7d57`.
Compared with the patch that the review examined:

| File | Change |
|---|---|
| `src/Gig/Check.zig` | `PathState.parted`; `noteParted`, `placeRedefined`, `hasDroppedDescendant`; the whole-value check in the `gig_drop` case; a store gives its destination a new value; destructor projections count as drop uses in the liveness pass; `holderDropStillActive` looks at enclosing places |
| `src/Sema.zig` | `gigRejectOwnedComptimeRead` and its calls in `fieldPtrLoad`, `zirElemVal`, `zirElemPtrLoad`, `zirElemValImm`, `zirLoad` and `fieldCallBind`; `gigHoldsUntrackableOwner`; `gigZirInstSrc`; the slot of an owned `const` is a run-time slot (`zirStoreToInferredPtr`, `zirAllocComptime`); an error for a `comptime` parameter after the 32nd (`funcCommon`) |
| `src/Type.zig` (new in the patch) | The name of a function type shows `unsafe` and `region(...)` |
| `lib/std/meta.gig` | `containsBorrow` names the qualified forms of `std.lang.Region` |
| `lib/std/Io/Writer.gig` | `written()` does not mark the block for an empty view |
| `doc/gig-keywords.md`, `doc/gig-vs-zig.md`, `doc/zig-keywords.md`, `doc/zig-to-gig.md` | The rules of this round |

`src/Gig/Lower.zig`, `src/Sema/type_resolution.zig`, `src/Zcu/PerThread.zig`, the other library files and the
other documentation files are as in the old patch.

# Part 1. The claimed holes

## Hole 1. A value that is destroyed as a whole loses a part on one path

**Confirmed.** A struct with `deinit`, an optional, a tagged union and an error union are destroyed by one
drop. The checker allowed such a drop on a path where a part of the value was already gone.

The review gives two programs. Both compile with today's compiler and with the old patch, and both destroy a
value twice. I ran them with a destructor that prints:

```gig
const o = makeOuter();          // Outer has `deinit`, which destroys its field `p`
if (c) {
    takeOuter(move o);
} else {
    take(move o.p);             // prints D1;
}                               // c == false: Outer.deinit runs and prints D1; again
```

The cause is as the review describes it. The check for "a field was moved out of a value with a destructor"
runs only when the value itself is not moved. After the join the value is "moved on some paths", so the check
is skipped, and the drop runs under a flag that only `move o` sets.

**It is wider than the review says.** The other path is not needed when the payload is a struct:

```gig
const opt: ?Pair = makeOptPair();   // Pair = struct { a: unique P, b: unique P }
if (opt) |pair| {
    _ = pair;
}                                   // today: prints D2;D1;D2;D1;
```

The capture is destroyed field by field at the end of its block, and `opt` is destroyed again as a whole.
Today's compiler accepts this. (The old patch rejects it, with a message about a destructor that the type does
not have.) Document 1 has this for a payload that is one owned value, where the simple form is correct; I
did not test a struct payload. Seven more forms behave the same: a union, an error union, a field moved out
of the capture, an optional that is a field of a struct, and `switch` captures.

With real memory the program of the review ends with a segmentation fault, today and with the old patch
(`memory_safety/whole_moved_on_one_path_field_on_another_double_free.gig`).

**Fix.** The place states cannot tell the fact after a join: a part also counts as moved on a path where
the whole value was moved. The review warns about exactly this trap. So the fact is kept per path:

- `PathState.parted` is a set of places. A place enters it when a place inside it is moved out
  (`consumeIfAffine`) or destroyed by a drop, while the place itself is alive. The set is joined as a union,
  copied where a path is the only one that continues, and cleared for a place that gets a new value.
- In the `gig_drop` case: when the place is not moved on every path and is in `parted`, the drop is an error.
  The message says what happened: a part was destroyed under another name (write `move` where it is bound),
  or a field was moved out of a value with a destructor, or a part was moved out of an optional or a union.

The old condition (`!isMoved(place) and hasMovedDescendant(place)`) is removed. It read the recorded states,
and with the joins of fix B these contain parts that count as moved only because the whole value was moved.
That made the old patch reject a correct program, which is the regression I found myself:

```gig
const g: G = .{ .o = .{ .p = make(1) }, .n = 0 };   // `o` has a destructor
if (c) takeG(move g);                               // old patch: "cannot move a field out of a value ..."
```

The review proposes a helper that asks whether any place inside the value has a consumer anywhere in the
function. That is not per path: it would reject a value whose part is moved on a path that ends in `@panic`.
`behavior/owned_optional_whole_or_moved_capture.gig` has this case.

**What the user writes.** `if (move opt) |pair|` makes the capture the owner; after that a field of `pair`
may be moved out. A capture of a struct payload without `move` is now always an error. It would be possible
to accept the simple form (when every owned field of the payload is gone on a path, treat the whole as
moved). That is a convenience and is not in the patch.

**Tests:** `compile_errors/whole_moved_on_one_path_field_on_another.gig`,
`optional_capture_in_branch_whole_moved_on_another.gig`, `union_capture_in_branch_whole_moved_on_another.gig`,
`error_union_capture_in_branch_whole_moved_on_another.gig`,
`field_of_capture_moved_whole_moved_on_another.gig`, `nested_optional_capture_whole_moved_on_another.gig`,
`struct_payload_capture_destroys_fields_twice.gig`, `struct_payload_switch_capture_destroys_fields_twice.gig`,
the memory test named above, and for the programs that must stay valid
`behavior/owned_optional_whole_or_moved_capture.gig` and
`behavior/nested_literal_destructor_field_moved_on_one_path.gig`.

## Hole 2. `Mutex(unique std.lang.Region)`

**The program of the review is rejected by the old patch**: "Mutex(T): the protected type 'unique
lang.Region' must not contain borrows". So this is not an open hole.

But the review is right about the code. `containsBorrow` compares `T == std.lang.Region`, and
`unique std.lang.Region` is a different type. The function then looks into the fields. It answers "true"
only because `Region.State` has a field `chunks: ?*raw Chunk`, a `Chunk` points to the next `Chunk`, and the
function gives the safe answer after 16 levels. A region type without such a chain would pass.

**Fix.** `containsBorrow` names the three forms: `std.lang.Region`, `unique std.lang.Region` and
`frozen std.lang.Region`.

Today's compiler accepts the program: it is problem 7 of document 1 with a region as the stored value.

**Test:** `compile_errors/mutex_of_region_handle.gig`.

## Hole 3. An owned value is read out of compile-time memory

**Confirmed in part.** The review lists three forms. I ran each:

| Form | Today | Old patch |
|---|---|---|
| `const ptr = comptime &make(1); eat(ptr.*); eat(ptr.*);` | rejected | rejected |
| `fn twice(comptime ptr: &unique P) void { eat(ptr.*); eat(ptr.*); }` | rejected | rejected |
| `const s: []unique P = comptime &.{make(1)}; eat(s[0]); eat(s[0]);` | accepted, destroys the value twice | the same |

The first two are rejected because `zirDeref` refuses `ptr.*` for an owned type in run-time code, whether the
pointer is known at compile time or not ("cannot move or copy unique value ... through a shared reference").
The review says that the load is folded; it is not reached.

**The third form is real, and it is one of a family.** A read that is not written `.*` has no such check.
With a pointer that is known at compile time Sema folds the read, the safety checker never sees it, and fix H
then gives every read a new owner. I tried seventeen programs of this kind. Today's compiler accepts all of
them, and the old patch has no check for them either (the six tests below fail with it):

- a field through a pointer to a struct (`c.p`, `c.*.p`, `@field(c, "p")`);
- an element through a pointer to an array or to a tuple (`pa[1]`, `pt[0]`);
- `inline for (s) |p|` over such a slice;
- a slice parameter that is `comptime` (`fn twice(comptime s: []unique P)`);
- a method that takes its object by value (`c.q.consume()`);
- `switch (c.u) { .a => |v| ... }`, `if (c.o) |v|`, `while (c.o) |v|` and `c.o orelse ...` on a field.

Globals are not a way in: a global of an owned type, or a global slice of owned values, is rejected without
`unsafe`.

**Fix.** I did not take the proposal of the review, which is to forbid such pointers when they enter run-time
code (a predicate `containsAffine`). Looking at an owned value through a pointer is harmless and is allowed at
run time. What is wrong is the copy. So the rule is the one that the checker has for run-time pointers,
applied where Sema would fold the read:

- A new function `gigRejectOwnedComptimeRead(block, src, result)`: in run-time code, a result that is known
  at compile time and has an owned type is an error, with the message of the checker.
- It is called where a value is read out of memory: `fieldPtrLoad`, `zirElemVal`, `zirElemPtrLoad`,
  `zirElemValImm`, `zirLoad`, and the three places in `fieldCallBind` where a method receives its object by
  value. A declaration that is looked up in a type (`T.decl`) is not a read of memory and is left out.

Fields that are not owned can still be read through such a pointer
(`behavior/comptime_made_owned_values_read_by_reference.gig`).

The review also notes that my check for `comptime` parameters skips parameters after the 32nd. That is true
of the code and cannot happen: `funcCommon` shifts a 32-bit mask by the parameter index, and a `comptime`
parameter after the 32nd stops the compiler with an internal error, today as well. The patch turns that into
an error ("a 'comptime' parameter must be one of the first 32 parameters"), so the limit that the check
relies on is stated in the code.

**Tests:** `compile_errors/comptime_slice_element_unique_read_twice.gig`,
`comptime_pointer_field_unique_read_twice.gig`, `comptime_pointer_to_tuple_unique_read_twice.gig`,
`inline_for_comptime_slice_unique_used_twice.gig`, `comptime_pointer_method_receiver_unique_read_twice.gig`,
`comptime_pointer_capture_unique_read_twice.gig` and `comptime_parameter_beyond_the_32nd.gig`.

## Hole 4.1. A default value of a field with an owned type

```gig
const Box = struct { p: unique P = make(1), n: u32 };
const b1: Box = .{ .n = x };
const b2: Box = .{ .n = x + 1 };      // b1.p and b2.p are both destroyed
```

**The review is right about the fact.** The initializer is computed once, and every literal copies the
result. Document 1 says that each literal is "built from the initializer, as if `make(1)` were written at each
literal". As a description of what the compiler does, that is wrong.

**I still do not count it as a hole**, for these reasons:

- No name is used twice. Each literal makes a new struct, and from then on its field is a tracked place: it
  is moved or destroyed once. Problems 8 and 8b were different: one binding could be handed on twice.
- "Computed once and copied" cannot be told apart from "computed at each literal". Gig has no mutable state
  at compile time: there is no `var`, and writes through raw pointers cannot be evaluated there.
- A type that must not be made at will protects itself with `unsafe_init`, and then its default value needs
  `unsafe` like any other literal of it. A type without that marker can be made by a literal anywhere.
- The rule that results is the rule of fix H: an owned value gets its owner where it enters run-time code.
  A default value enters at each literal that uses it. Rust treats `const` items of a type that is not `Copy`
  the same way: every use is a new value.

The second point of the review, that an unused default of a `must_consume` type is "dropped silently", follows
the same rule: nothing has entered run-time code.

**What a ban would cost.** I built a compiler that rejects a default value for a field of an owned type and
ran the whole suite and the tests of the standard library with it: nothing fails. Nothing in the repository
uses such a default. So a ban is free today, if a uniform rule "owned values do not come from compile-time
positions" is preferred. It is three lines in `resolveStructDefaultsInner`
(`src/Sema/type_resolution.zig`):

```zig
if (mode == .normal_fields and field_ty.isAffine(zcu)) {
    return sema.fail(block, default_val_src, "a field of the owned type '{f}' cannot have a default value", .{field_ty.fmt(zcu)});
}
```

The patch does not contain it. Its documentation states the rule as it is.

## Hole 4.2. An array of values without a size

**Confirmed.** Fix H.4 rejects a `unique` struct, union or enum that has only one possible value, because
such a value never becomes an instruction. `[1]unique Token` also has only one possible value, and the check
looked at the outer type only. In run-time code such an array cannot be made (the token inside is rejected),
but it can be made at compile time and then handed on twice:

```gig
const a = comptime issueArr();   // [1]unique Token, Token has no fields and is `must_consume`
spendArr(a);
spendArr(a);                     // accepted by today's compiler and by the old patch
```

**Fix.** `gigHoldsUntrackableOwner` looks into arrays of a length above zero.

**Test:** `compile_errors/zero_sized_unique_in_array_used_twice.gig`.

# Part 2. The claimed regressions

## Regression 1. A labeled `switch` with owned payloads

**Confirmed.** A state machine whose state holds a struct with owned fields compiles today and is rejected
by the old patch ("use of partially moved unique value"):

```gig
sw: switch (St{ .step = .{ .pair = makePair(1), .left = n } }) {
    .step => |s| {
        take(move s.pair.a);
        if (s.left == 0) continue :sw .{ .done = 7 };
        continue :sw .{ .step = .{ .pair = makePair(3), .left = s.left - 1 } };
    },
    .done => |v| return v,
}
```

The cause is the one the review names. With fix C.1 the store of `continue :sw` moves the new value into the
operand slot, but what was recorded for the fields of the old value stayed.

**Fix.** As the review proposes: a store of an owned value gives its destination a new value
(`placeRedefined`: the entries of the place and of the places inside it are removed from the states, from
`dropped` and from `parted`).

One more observation. A state machine with a payload that is a single owned value is rejected by *today's*
compiler ("use of moved unique value") and accepted with the patch, old and new. Fix C.1 repairs it.

**Tests:** `behavior/labeled_switch_state_machine_with_owned_payload.gig` (three state machines) and
`behavior/labeled_switch_state_machine_single_owned_payload.gig`.

## Regression 2. Destructuring a `comptime` tuple of owned values

**Confirmed.** `const a, const b = comptime .{ make(1), make(2) };` with one use of each name is correct. It
compiles today and was rejected by the old patch ("unable to resolve comptime value"). Document 1 listed this
as an open point of the prototype; the review is right to call it a regression.

**Fix, in Sema.** The review proposes to change AstGen so that it no longer asks for a compile-time slot when
the initializer is a `comptime` expression. I did not do that: AstGen does not know the type, and for values
that are not owned the names must stay known at compile time (`const n, const m = comptime ...; [n + m]u8`).
The type is known in Sema:

- `zirStoreToInferredPtr`: when a run-time value of an owned type is stored into the compile-time slot of a
  `const`, the slot becomes an ordinary run-time slot.
- `zirAllocComptime`: a typed slot of an owned type in run-time code is a run-time slot. This is the form
  `const a: unique P, const b: unique P = comptime ...`, which the review does not mention and which failed in
  the same way.

After this, using a name twice gives "use of moved unique value". Today's compiler accepts it and destroys the
value twice; the old patch rejected it with the wrong message.

**Test:** `behavior/comptime_destructure_owned_single_use.gig` (untyped, typed, and values that are not
owned).

## Regression 3. Messages, and the signature of an `unsafe fn`

Document 1 listed all three as open.

- **The error of H.4 was reported at the start of the function.** Done: `gigZirInstSrc` gives the location of
  the instruction.
- **The name of a function type did not show `unsafe` and `region(...)`.** Done in `Type.print`. A function
  type has no parameter names, so positions are printed: "incompatible types: '&fn ([]u8, []u8) region(#0)
  []u8' and '&fn ([]u8, []u8) region(#1) []u8'".
- **`@TypeOf(p.*)` in the signature of an `unsafe fn` is rejected.** Not done. The change is to evaluate the
  parameter types and the return type of an `unsafe fn` with `unsafe_ctx = true`, in the declaration and in
  each instance of a generic function. It is not needed for safety, and the remedy is to name the type.

## Regression 4. Design G.2

**Agreed: G.2 as written in document 1 is not sound.** It adds what the stored value borrows to the slot of
the mutex `L`, and then relies on `L` being alive. I read how the checker decides that: a use of a pointer
keeps a slot alive only when the pointer is a projection of the slot (`markHolderRef`). A reference to the
mutex that comes back from a call, or that sits in a struct, is not, and it does not carry what was added to
`L`. So the stored value can outlive what it borrows.

I could not run the program of the review against G.2, because G.2 was never built. With today's compiler the
program compiles (it is problem 7), also without `freeze`. With the patch it is rejected by G.1.

**Replacement (design only, not built).** I take the idea of the review: a mutex is bounded by what it was
made with, and nothing is added later.

- `init(allocator, initial)` is annotated `region(allocator, initial)`. The patch already has this. The
  mutex value then borrows what `initial` borrows.
- The type names the methods that store an argument, as in document 1
  (`pub const stores_argument = .{"release"};`).
- At a call of such a method with the object `m` and a stored argument `v` whose type holds a borrow: take
  the origin of `v` and remove the loans on the place of `m` itself (a value that `acquire` returned has
  one). What is left must be static, or contained in what the mutex borrows: the origin of the pointee of
  `m`. For a parameter `m` that is the `.*` origin of that parameter.

Every reference to the mutex already carries what the mutex borrows, so no reference can outlive it. I
checked that the checker does this today for an ordinary struct that holds a slice: a reference to the
struct, a reference that comes back from a call, and a reference inside another struct each keep the buffer
from being freed. `Mutex(OwnedSlice(u8))` works when the slices come from the allocator that the mutex was
made with.

G.1 stays in the patch until this is built and tested.

# Part 3. The improvements

1. **`holderDropStillActive` should use `effectiveState`.** Adopted with one change. As proposed it would
   answer "alive" for every holder that has no recorded state, which is the opposite of today. The function
   now uses `effectiveState` only when a state is recorded.

   I found no program where this alone changes the result. The false error that the review has in mind has
   another cause. Today's compiler rejects this correct program:

   ```gig
   const pair = makePair(&x);    // `pair.h` has a destructor and holds the borrow
   takePair(move pair);
   take(move x);                 // "cannot move unique value while a shared borrow is still active"
   ```

   Sema makes a projection `pair.h` to feed the destructor of that field, and the liveness pass counted the
   projection as an ordinary use of `pair` after the move of `x`. Now such a projection counts as a drop use:
   it keeps the holder alive only if that drop still runs. For a holder without a recorded state the answer
   stays "alive" (`drop_proj_operands`). Twelve programs in which the holder is not moved, or moved on one
   path only, are still rejected. This is the last item of point 5 of the review, used for precision instead
   of for speed. Test: `behavior/holder_moved_then_lender_moved.gig`.

2. **`written()` should not mark the block when the length is zero.** Adopted. Moving the buffer in
   `toOwnedSlice` instead of copying it is an optimization of code that the patch does not otherwise change;
   not adopted.

3. **`Flags.moves` allocates a list for each move.** Not adopted. Only a move of a value that has a drop flag
   gets a list. Those are rare.

4. **Clear the drop flag where the place is defined** (the leak in a loop, document 1). Not in the patch,
   and it is not three lines. `Lower.zig` cannot add an instruction after the definition; it can only replace
   a marker. The marker that is at hand is the drop that the checker removed on the path where the value was
   moved. Clearing the flag there is wrong: with a second name, two drops of one place lie on one path.

   ```gig
   const a = make(1);
   if (c) {
       const b = a;
       take(move b);     // sets the flag
   }                     // the drop of `b` is removed here; clearing the flag here ...
                         // ... makes the drop of `a` at the end run on a moved value
   ```

   A correct fix needs a marker at the definition of each binding that can get a flag, which Sema would emit
   and `Lower.zig` would turn into the store or remove. It is a leak and not a memory error, so it stays
   open.

5. **Other points.** The location for H.4 and the names of function types are done (Regression 3). Not done:
   the signature of an `unsafe fn` (Regression 3); a common type for two function pointers with different
   `region(...)` clauses, which is a convenience; and fix K, which is still a design without a failing
   program.

# Part 4. What changes in document 1

**Three more problems**, in the numbering of document 1. All three are in today's compiler.

| # | Problem | Effect | Fix |
|---|---|---|---|
| 2d | A value that is destroyed as a whole (a struct with `deinit`, an optional, a union, an error union) loses a part: on another path than the one that moves it, or under a capture of a struct payload | value destroyed twice, double free | `parted` (Hole 1) |
| 8c | An owned value is read out of compile-time memory through a slice or a pointer | value used twice | `gigRejectOwnedComptimeRead` (Hole 3) |
| 8d | An array of owned values without a size is not tracked | value used twice | `gigHoldsUntrackableOwner` (Hole 4.2) |

Like problems 8 and 8b, I know no way to corrupt memory through 8c and 8d with today's library.

The audit now lists seventeen ways to break an ownership or lifetime rule in a program without `unsafe`.

**Two more correct programs that today's compiler rejects**, next to problem 10: a labeled `switch` whose
state holds one owned value (Regression 1), and "move the holder, then move what it borrowed"
(Improvement 1). Both are accepted with the patch.

**Statements of document 1 that no longer hold.**

- Problem 8, the paragraph on default values of struct fields: the value is computed once and copied, not
  built at each literal. The conclusion stays; the reasons are in Hole 4.1.
- Fix B, the `gig_drop` case: the check `!isMoved(place) and hasMovedDescendant(place)` is replaced by the
  check with `parted`.
- Fix C.2, "A second name in the same block stays valid": this holds for `const b = a;`, for a field and
  for destructuring (checked again). A capture is different when the payload is a struct: it needs `move`
  also when it is not inside a branch (problem 2d).
- Fix G.1: `containsBorrow` covered `unique std.lang.Region` only through its depth limit.
- Fix G.2: replaced (Regression 4).
- Fix H: the hook does not cover reads that Sema folds (8c), and H.4 did not look into arrays (8d).
- "The prototype", open points: the location of the H.4 error, the message for a destructured `comptime`
  tuple, and the name of function types are closed.
- "Order of work", the last sentence: the audit has 83 tests now, not 58.

**Also for fix D** (from the round on documentation, repeated here because the review does not have it): a
`region(...)` clause in a function type expression is parsed and not kept.

# Part 5. Tests

25 new tests: 17 in `compile_errors/`, 1 in `memory_safety/`, 7 in `behavior/`. The audit has 83 tests now.

| Problem | Tests | With the new patch |
|---|---|---|
| 2d | `compile_errors/whole_moved_on_one_path_field_on_another.gig`, `optional_capture_in_branch_whole_moved_on_another.gig`, `union_capture_in_branch_whole_moved_on_another.gig`, `error_union_capture_in_branch_whole_moved_on_another.gig`, `field_of_capture_moved_whole_moved_on_another.gig`, `nested_optional_capture_whole_moved_on_another.gig`, `struct_payload_capture_destroys_fields_twice.gig`, `struct_payload_switch_capture_destroys_fields_twice.gig` | rejected |
| 2d | `memory_safety/whole_moved_on_one_path_field_on_another_double_free.gig` | rejected: "needs the whole value" |
| 2d | *`behavior/owned_optional_whole_or_moved_capture.gig`*, *`behavior/nested_literal_destructor_field_moved_on_one_path.gig`* | run |
| 7 | `compile_errors/mutex_of_region_handle.gig` | rejected |
| 8c | `compile_errors/comptime_slice_element_unique_read_twice.gig`, `comptime_pointer_field_unique_read_twice.gig`, `comptime_pointer_to_tuple_unique_read_twice.gig`, `inline_for_comptime_slice_unique_used_twice.gig`, `comptime_pointer_method_receiver_unique_read_twice.gig`, `comptime_pointer_capture_unique_read_twice.gig` | rejected: "through a shared reference" |
| 8c | *`behavior/comptime_made_owned_values_read_by_reference.gig`* | runs |
| 8d | `compile_errors/zero_sized_unique_in_array_used_twice.gig` | rejected: "has no size at run time" |
| 8 | `compile_errors/comptime_parameter_beyond_the_32nd.gig` | rejected (today: the compiler stops with an internal error) |
| 8 | *`behavior/comptime_destructure_owned_single_use.gig`* | runs |
| labeled `switch` | *`behavior/labeled_switch_state_machine_with_owned_payload.gig`*, `behavior/labeled_switch_state_machine_single_owned_payload.gig` | run |
| borrows | `behavior/holder_moved_then_lender_moved.gig` | runs |

The five tests in italics pass with today's compiler. They guard against a fix that rejects too much; three
of them fail with the old patch. The other 20 fail with today's compiler.

With today's compiler the suite reports 399 passed and 75 failed: the 55 failures of document 1 and these
20.

# What was run

- 102 small programs for the claims of the review and for the forms around them. Each was compiled with
  the new patch and, unless it uses something that only the patch has, with today's compiler; some also with
  the old patch. The accepted ones were run.
- The 25 new tests through `test/gig/runner.zig`: new patch 25 passed; today's compiler 5 passed, 20 failed;
  old patch 6 passed, 19 failed.
- The whole patch was applied to commit `427dd0b8` in a new copy and the compiler was built from that copy.
  The suite with the 25 new tests: 474 passed, 0 failed. The tests of the standard library: passed, with the
  same output as with the unchanged compiler. The runs used empty caches.
- The same suite with today's compiler and the library of commit `427dd0b8`: 399 passed, 75 failed. The 75
  are the 55 failures of document 1 and 20 of the new tests.
- Both runs again on commit `c8ef7d57`, with its library and its test runner: 474 passed and 0 failed with
  the patch; 399 passed and 75 failed without it, the same 75 tests. The tests of the standard library pass
  with the patch.
- Before that, the suite was run in full at two earlier states of the patch (449 of 449 and 470 of 470).

# What is still open

- The signature of an `unsafe fn` is not evaluated as `unsafe` code.
- The leak of a drop flag in a loop (Improvement 4).
- The parts without a prototype: K, F.3, G.2 in its new form, E.2.
- A capture of a struct payload without `move` could be accepted in its simple form (Hole 1).
- The messages are drafts.
- Seen and not followed up: `std.sync.Mutex(?T).init(alloc, null)` stops today's compiler with an internal
  error in `coerceExtra`. It has nothing to do with the patch.
