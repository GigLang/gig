# Local `var`: review of the third response and of plan v7

| | |
|---|---|
| Subject | [2-local-var-review3-carbon4max.md](2-local-var-review3-carbon4max.md) (findings V6-G1 to V6-G5) and [2-local-var-revised3-carbon4max.md](2-local-var-revised3-carbon4max.md) (plan v7), both by Gemini 4 Carbon |
| Earlier documents | v1 [2-local-var-initial-carbon4max.md](2-local-var-initial-carbon4max.md); reviews [1](2-local-var-review-fable5.2.md), [response 1](2-local-var-review-carbon4max.md), [2](2-local-var-review2-fable5.2.md), [response 2](2-local-var-review2-carbon4max.md), [3](2-local-var-review3-fable5.2.md); plans [v2](2-local-var-revised-fable5.2.md), [v3](2-local-var-revised-carbon4max.md), [v4](2-local-var-revised2-fable5.2.md), [v5](2-local-var-revised2-carbon4max.md), [v6](2-local-var-revised3-fable5.2.md) |
| Result | Plan v8: [2-local-var-revised4-fable5.2.md](2-local-var-revised4-fable5.2.md) |
| Author | Claude Fable 5.2 |
| Date | 2026-12-18 |
| Compiler state | `136dadbd`, the commit that renames ZIR to GIR. The line numbers cited are also those of `c79effb9`. |
| Evidence | Reading of the sources only. Nothing was compiled or run. Every statement about behaviour is an argument from the code. Section 5 lists the programs that decide them. |

## 1. Verdict

1. **Four of the five findings point at something real.** V6-G3 is the most important item of this round
   and a defect of today's compiler: safe code can write through a pointer, for example with
   `@memset(@constCast(&c), 0)`. My plan rested on "a pointer cast requires `unsafe`" and cited one of the
   two functions that implement casts. V6-G2 (a link that ends on an instruction that is not a place),
   V6-G4 (the lowering of the raw door) and V6-G5 (two omissions in my stage lists) are right as well.
2. **V6-G1 is not a gap in the rule, but the rule was written loosely.** v6 leaves out of X3c "the slot of
   the variable and the pointers into it". The response takes the map that I named in parentheses as the
   filter. Both of its programs are rejected by the rule as written. v8 states the rule as a property that
   cannot be read two ways: X3c leaves out exactly what X3a checks.
3. **The two programs that carry V6-G2 do not reach the defect** (T1). In this compiler a field read is a
   field pointer and a load, and the load finds the right place today. The defect is reached through a
   destructuring. The tests that v7 adds for V6-G2 would pass on today's compiler and show nothing.
4. **Four points of v7 need a correction**: its form of I1 accepts the case that I1 was written for (T2);
   one of its tests is rejected by its own rule (T3); it moves the "never assigned" check into Sema, where
   it cannot be decided (T4); and its gate on `@memcpy` and `@memset` depends on the kind of pointer where
   it need not (T5).
5. **The raw door needs less, not more.** v7 answers V6-G4 with four patches in three stages of the
   compiler. v8 removes the mechanism. The raw door becomes the cast that `lib/std` writes today, with the
   `@constCast` implied. The checker gets no code for it (2.4).
6. **v7 is not the complete document its header announces.** Its sections 9 and 10 refer to v6 for their
   content. Its list of assumptions has 4 items where v6 had 13; the rest are marked "confirmed by
   reading". T1 shows what reading is worth without a run: a trace through an instruction that the
   compiler does not emit there. v8 keeps the full list.

| Finding | My reading | In v8 |
|---|---|---|
| V6-G1, X3c skips spilled copies | Not what v6 says; both programs are rejected. The sentence was loose. | X3c as a property (I2): it leaves out what X3a checks |
| V6-G2, links that ignore `ptr_place` | Right as a mechanism. The two programs do not reach it; a destructuring does. | Every link goes through `placeOf`; I1 in two parts |
| V6-G3, writes without `unsafe` | Right. A defect of today's compiler, and of my evidence for R1. | Stage A0: the write gate (W1–W3) |
| V6-G4, lowering of the raw door | Right for v6's lowering, in all four parts. | The lowering is removed: U1 is a cast of the reference |
| V6-G5a, `var` with `align` | Right. | A variable's slot is known from its marker, not from the instruction that allocates it |
| V6-G5b, store of a constant | Right. By my reading the effect today is a false error, not a missed destructor. | Stage A0 |
| T1 (new) | v7's tests for V6-G2 pass today. | Tests use the destructuring form |
| T2 (new) | v7's I1 is satisfied by an unlinked pointer. | I1a and I1b |
| T3 (new) | v7 expects a program to run that its X3c rejects. | The row uses `move` |
| T4 (new) | "Never assigned" cannot be decided in Sema. | V3 stays in AstGen |
| T5 (new) | The memory builtins should require `unsafe` whatever the pointer. | W3 |

## 2. The five findings

### 2.1 V6-G1: which names X3c leaves out

v6, section 11, says of the walk of X3c: "It leaves out the slot of the variable and the pointers into it
(`local_slot_root`): those carry loans and belong to X3a." The response reads this as "leave out every
instruction that has an entry in `local_slot_root`".

What the code gives for a spilled copy, `&b` where `b` is a second name of `x` (`S` is the slot of `x`):

| Instruction | `local_slot_root` | `aliases` | Exempt from X3a | In the walk of X3c |
|---|---|---|---|---|
| the spill slot (`Sema.zig:31912`) | itself (`Check.zig:2365`) | `S` (`Check.zig:2427`) | yes (`2366`) | yes |
| the pointer to it (`Sema.zig:31924`) | the spill slot (`Check.zig:3026`) | `S` (`Check.zig:3045`) | yes (`3014`) | yes |
| a pointer to `x` itself (X2) | `S` | `S` | no (X2.5) | no |

Neither spill instruction is "the slot of the variable" or "a pointer into it". Both name the place `S`,
so both are in the walk. The pointer has a reference type, so liveness follows it. In the first program
of the response it is used after the assignment, and X3c rejects the assignment. The same holds for the
second program (`readToken(&b)` after `tok = makeToken(2)`).

What is right in the finding:

- The table shows why X3c must take these two instructions: X3a never sees them. A constant's own slot
  and pointer are exempt from the loan check (`Check.zig:1748`), and a spilled copy is such a constant.
  This is worth stating as an invariant, and v8 does (I2): every instruction that names a place
  overlapping `P` is checked by X3a or by X3c. X3c leaves out `S` and the pointers into `S` that X3a does
  not exempt, and nothing else.
- An implementer could read my sentence as the response did. The result would be a use after free in safe
  code. A rule that can be read that way is not finished.

The second half of the proposed fix (test liveness by a drop marker without asking whether the drop still
runs, `holderDropStillActive`) is what v6 says in words: "the end of the name's scope counts as a use,
whatever the state of the place is then". v8 names the function as well.

### 2.2 V6-G2: a link that ends on an instruction that is not a place

The mechanism is as the response describes it. The id of a field's place is the first instruction that
projects the field (`Check.zig:1562-1572`). A later projection of the same field is tied to that id only
through `ptr_place` (`Check.zig:2916`, `2973`); it gets no entry in `aliases`. Two handlers look up
`aliases` alone: the store into a spill slot (`Check.zig:2426`) and the handler of casts and payloads
(`Check.zig:3005`, used at `3045`). When their operand is a later projection, the link they make ends on
that instruction. A move through the link is recorded there (`consumeIfAffine`, `Check.zig:1785-1787`),
and the place stays `initialized`.

**T1. The two programs of the response do not take this path.** Both assume that `s.opt` is a field value
(`.agg_field_val`). In this compiler a field read is lowered to a pointer to the field and a load:
`AstGen.zig:6401` emits `field_ptr_load` on a reference to the object, and `Sema.zig:26783-26784` turns
it into a field pointer and a load. The load handler looks up `ptr_place` first (`Check.zig:2526`). So in

```gig
inspect(&s.opt);
if (s.opt) |v| consume(move v);
```

`v` is linked to the load, the load to the canonical place, and the move is recorded correctly. The second
program, `s.buf.append(1)`, takes the receiver by reference (`AstGen.zig:10633`) and loads through a field
pointer as well. By my reading both destroy the value once today.

A field value is produced where there is no pointer to go through: in a destructuring
(`AstGen.zig:11181`, `Sema.zig:28231-28272`). That is where the defect is reached:

```gig
fn twice(pair: struct { unique Buf, u32 }) unique Buf {
    inspect(&pair[0]);        // first projection of field 0: a field pointer, the id of the place
    const buf, _ = pair;      // second projection, by value: tied to the place by `ptr_place` only
    return buf.append(1);     // the receiver is spilled; the link ends on the instruction of `buf`
}                             // the move is recorded there, and the field is destroyed again
```

The same happens with `if (opt) |v| consume(move v);` on a destructured optional. A double destruction in
today's compiler, by reading; it is the first program of section 5.

The fix of the response is right: every link is made with `placeOf` of the operand, and `placeOf` also
looks up `ptr_place` for the instruction that `aliases` leads to. v8 adopts it and states what it
establishes: the target of a link is always the id of a place.

**T2. I1 in v7 accepts the case that I1 was written for.** v7 asserts in `consumeIfAffine` that the place
of a move is registered: `state.places.contains(root) or c.place_parent.contains(root)`. But the handlers
that make a link also register whatever id they computed: the load (`Check.zig:2528-2529`), the spill
store (`2431-2432`), the field value (`2969-2975`). Take a payload pointer without a link, as in today's
compiler. It is the defect V4-G1, for which I1 was introduced:

```gig
if (opt) |*p| consume(move p.*);   // `p` has no link; the load takes `p` itself as the place
```

The load enters `p` into `state.places` before the move is checked. The assertion of v7 holds, and the
value behind `opt` is destroyed twice. v6's I1 stopped the compiler here. For the same reason v7's form
misses the spilled case of V6-G2 (the program above): the spill store has registered its operand. It
catches the payload case. Two assertions are needed, and neither asks `state.places`:

- **I1a** (v6): a pointer through which an owned value is loaded has a link, or is itself a slot or a
  parameter.
- **I1b** (from V6-G2): where a link is made, its target is the id of a place: `ptr_place` has no entry
  for it, or the entry is the target itself.

### 2.3 V6-G3: safe code can write through a pointer today

Confirmed by reading, in both parts.

- A cast chain made only of `@constCast` and `@volatileCast` is lowered to its own instruction
  (`AstGen.zig:9328-9342`) and analysed by `girPtrCastNoDest` (`Sema.zig:22879-22911`). That function does
  not call `requireUnsafe`. It clears the `const` flag and leaves the pointer as it is otherwise: applied
  to `&T` it yields a mutable pointer that is not raw. The other cast function requires `unsafe` in its
  first lines (`Sema.zig:22276`), with a message that names `@constCast`.
- `@memcpy`, `@memmove` and `@memset` reject a constant destination (`Sema.zig:25126-25128`,
  `25386-25388`). They do not call `requireUnsafe`, also not for a raw pointer.

Together: `@memset(@constCast(&c), 0)` writes to a constant in safe code. The builtins take an array or a
slice, so this reaches every array and every slice that safe code can name: also one behind a live
reference, and one that a task reads. And safe code that holds a raw slice writes through it with
`@memset(p, 0)`, although a store through a raw pointer requires `unsafe` (`Sema.zig:30732`).

This is my error as much as the compiler's. v6 says in U1 that "a pointer cast requires `unsafe`
(`Sema.zig:22276`)", and the third review repeats it. I read one of the two functions. R1 ("one door for
writes") is a claim about every way to write, and I had not listed them. The list, from
`src/frontend/BuiltinFn.zig`:

| Writes through a pointer operand | Requires `unsafe` today |
|---|---|
| a store through a raw pointer | yes (`Sema.zig:30732`) |
| `@atomicStore`, `@atomicRmw`, `@cmpxchgStrong`, `@cmpxchgWeak` | yes (`Sema.zig:24335`, `24253`, `23709`) |
| `@memcpy`, `@memmove`, `@memset` | **no** |
| `@cVaArg`, `@cVaCopy`, `@cVaEnd` | no; they want a mutable pointer that is not raw (`Sema.zig:21591-21598`) and are not used in `lib/` or `test/` |

**T5. The gate on the memory builtins should not depend on the kind of pointer.** v7 requires `unsafe`
when the destination or the source is raw. That leaves a destination that is mutable and not raw. v7
closes the one producer it found, `@constCast`. The type itself stays expressible: `@Pointer` builds a
pointer from attributes, takes `const` from them and ignores `is_raw` (`Sema.zig:20576-20588`; no use of
`attrs.is_raw` in Sema). A note in `lib/std/meta.gig:151` says that `@Pointer` aborts the compiler today,
so this is not reachable now; it becomes reachable when someone repairs the builtin. A rule on the
consumer does not depend on that:

- **W1.** Every pointer cast requires `unsafe`. Both cast functions call the check.
- **W2.** A mutable pointer that is not raw is not a type of the language. It is the compiler's type for
  a slot. `@constCast` on a safe reference is an error unless it is part of a cast to a raw pointer, and
  `@Pointer` must not build the type.
- **W3.** A builtin that writes through a pointer operand requires `unsafe`: the three memory builtins and
  the three `@cVa…` builtins join the atomic ones.

Nothing in the tree needs the old behaviour, by a text search: `lib/std` has no call of the three memory
builtins and no `@constCast` outside a chain with `@ptrCast` (64 uses); the tests call the memory builtins
inside `unsafe fn` (`test/gig/stdlib/compiler_rt_mem*.gig`); the only `@constCast` that stands alone, in
two lines of one test, is inside `unsafe` and is applied to a pointer field of an owned slice
(`container_pointee_borrows_and_frozen_drops.gig:101-102`), which I take to be raw.

### 2.4 V6-G4: the raw door

All four parts are right for the lowering that v6 describes: resolve `&place` to the slot, record the
cast in Sema, and let the checker skip it. That lowering creates a mutable pointer outside a commit (a),
has to find every instruction the cast emits (b), has to decide in AstGen what only Sema knows (c), and
skips a check together with the links (d). v7 patches each. The patches add a set in Sema, a second
producer of mutable pointers, a special case in the checker, and a move of V3 into Sema (T4).

There is a smaller design. `lib/std` writes to a local today with `@ptrCast(@constCast(&cell))`: a cast
of a reference to a raw pointer. Everything about it exists and is exercised by 54 sites. For a variable,
the only thing wrong with it is the `@constCast`, which says something false: the storage is not
constant. So:

> **U1.** In `unsafe` code, `@ptrCast(&place)` to a mutable raw pointer needs no `@constCast` when `place`
> is a place of a variable (P1, P2). It is otherwise the cast of the reference `&place`.

What this does to the four parts:

| Part | With v8's U1 |
|---|---|
| (a) a mutable pointer to `s.len`, `u.a`, a field of a `frozen` variable | No mutable pointer is made. `&place` is the reference of X2; its field pointers are constant and keep `frozen`. Whether the `@constCast` is implied is decided by the type walk that checks the place of a commit (P2). `&s.len` fails it and needs `@constCast` as today. |
| (b) a slice as destination; the binding-pointer test | No case. The operand of the cast is the reference, not the slot, so the test for a binding pointer (`Check.zig:3010-3012`) cannot match it. |
| (c) V3, and casts without `@ptrCast` | AstGen takes the form only when the chain contains `@ptrCast`. V3 stays in AstGen (T4). |
| (d) a moved field | The cast is handled by the checker's ordinary branch, which checks its operand first (`Check.zig:3002`). |

The checker treats the result as it treats the result of `@ptrCast(@constCast(&c))` today: a raw pointer
type carries no loan (`Type.zig:369`), so the pointer is not followed. The mutable pointer to a slot keeps
one producer and one consumer, the commit.

**T4. V3 cannot move into Sema.** v7 lets Sema report "never assigned" at the end of a function, so that
`const r: &U = @ptrCast(&x);` does not count as an assignment. Sema analyses a function once per
instantiation and only if it is referenced, and it does not analyse a branch that is dead at compile
time. A variable that is assigned under `if (T == u8)` would be reported in every other instantiation, and
a function that nothing calls would not be checked at all. The check is a lint on the source, and AstGen
is where the whole source is seen (`AstGen.zig:3462`). Today any `&x` counts there
(`AstGen.zig:8708`); v8 counts a commit and `@ptrCast(&place)`. A variable that is only cast to a safe
reference then escapes the lint. That is a missed hint in `unsafe` code, not a safety question.

### 2.5 V6-G5: two omissions in the stage lists

**(a)** Right. A declaration with `align(...)` is allocated by a third instruction
(`AstGen.zig:3611-3632`, `3867-3890`), and v6 named two. A list of instructions invites a fourth. v8 uses
what it already has: the marker that follows the initializer of every `var`. Sema records the slot when
it analyses the marker, whatever allocated it.

**(b)** Right. v6 states the rule (O2.1: "whatever the stored value is, also a constant") and lifts the
guard at `Check.zig:2492` only in stage A. `continue :sw .done` stores a constant today
(`Sema.zig:10693`), so the guard goes in stage A0. On the effect today I read something milder than the
response: after a move in the prong, the slot stays `moved`, and the next capture loads from a moved
place, which is an error (`Check.zig:2510`). That is a rejected valid program, not a skipped destructor.
A test decides.

The note on lowering is right and v8 keeps it: a body is rewritten in place and cannot grow
(`Lower.zig:705-740`), so a flag reset takes the place of its instruction as a block, as the marker of a
move does (`Lower.zig:334-356`).

## 3. Three more points on v7

**T3. A test that v7's own rule rejects.** v7 lists under "must run correctly":

```gig
while (c) { const b = x; inspect(&b); x = next(move b); }
```

The response argues that `b` and its spill are defined again in every round, so they are not live at the
assignment. But `b` has a drop marker at the end of the loop body, after the assignment
(`alias_binding_in_branch_destroys_value_twice.gig` shows the marker of such a name). X3c counts the end
of the scope as a use, and v7 asks for exactly that test (`isLiveAfterDrop` without
`holderDropStillActive`). So the program is rejected, for a type with a destructor. It has to be: `b`
names the place of `x`, and its marker would destroy the new value of `x`. The program that runs is
`const b = move x;`. Then `b` is a place of its own.

**The binding-pointer test.** v7 tightens it in stage A0 so that it never matches a raw or a mutable
result. With v8's U1 nothing depends on that. I see no instruction today that it would change, and it can
be added as an assertion.

**The document.** v7 says it "does not need the earlier plans beside it". Its section 9 reads "Unchanged
from v6", and its section 10 "All items in Section 10 of v6 carry over unchanged". It also drops the
example programs of section 5 and the reasons for D1 and D2. v8 is complete again.

## 4. v8 against v7

| Topic | v7 | v8 |
|---|---|---|
| X3c, what is left out | `S` and the pointers into `S` that are not binding pointers | the same set, stated as invariant I2 with X3a |
| Links | `placeOf` at four sites, with a second lookup | every link through `placeOf`; I1b at the point where a link is made |
| I1 | the place of a move is in `state.places` or `place_parent` | I1a (pointers, as v6) and I1b (targets) |
| Casts | `girPtrCastNoDest` requires `unsafe`; no mutable non-raw result | the same (W1, W2) |
| Memory builtins | `unsafe` when a pointer is raw | `unsafe` always, with the `@cVa…` builtins (W3) |
| Raw door | slot projection, a set in Sema, a checker case, four patches | a cast of the reference with `@constCast` implied; no checker code |
| V3 | in Sema | in AstGen |
| Variable slots | three allocation instructions | the marker after the initializer |
| Constant stores | stage A0 | stage A0 |
| `comptime var` | "as in Zig" | the same surface as a run-time variable: `&x` is `&T` (V4) |
| Tests for V6-G2 | field reads | destructuring |
| Section 12 | 4 items | 17 items; what both sides read is marked |

Unchanged from v6 and v7: R2–R8, V1, V2, P1–P5 with D1, A1–A3 and W5, X1, X3a, X3b, X4–X6, U3, L1–L4,
O1–O6, C1–C3, the four `unsafe_init` markers, and the stages.

## 5. What a test must confirm

Each is one small program. The first six concern today's compiler.

1. V6-G2 in the form of section 2.2 (`inspect(&pair[0]); const buf, _ = pair; return buf.append(1);`):
   the destructor runs twice.
2. T1: the two programs of the response (`if (s.opt) |v| consume(move v)` and `s.buf.append(1)`, each
   after `&s.field`) destroy once.
3. V6-G3: `@memset(@constCast(&c), 0)` compiles in safe code and changes `c`; `@memset(p, 0)` with a raw
   slice `p` compiles outside `unsafe`.
4. T2: `if (opt) |*p| consume(move p.*);` destroys twice (V4-G1), and the place of the move is the
   pointer instruction.
5. V6-G5b: a labeled `switch` on an owned union whose prong moves the capture and continues with a
   constant. Expected by my reading: "use of moved value".
6. `@Pointer(.one, .{}, u32, null)`: the note in `lib/std/meta.gig` says the compiler aborts.
7. After stage A, V6-G1: both programs of the response are rejected by X3c.
8. After stage A, T3: the loop with `const b = x` is rejected for a type with a destructor and accepted
   with `const b = move x`.
9. After stage A, U1: `@ptrCast(&x)` to a raw pointer is rejected for a moved `x` and for `&s.len`; the
   variable is read back correctly with `-OReleaseFast`.
