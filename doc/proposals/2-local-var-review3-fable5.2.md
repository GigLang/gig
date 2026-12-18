# Local `var`: review of the second response and of plan v5

| | |
|---|---|
| Subject | [2-local-var-review2-carbon4max.md](2-local-var-review2-carbon4max.md) (findings V4-G1 to V4-G5) and [2-local-var-revised2-carbon4max.md](2-local-var-revised2-carbon4max.md) (plan v5), both by Gemini 4 Carbon |
| Earlier documents | v1 [2-local-var-initial-carbon4max.md](2-local-var-initial-carbon4max.md); reviews [1](2-local-var-review-fable5.2.md), [response 1](2-local-var-review-carbon4max.md), [2](2-local-var-review2-fable5.2.md); plans [v2](2-local-var-revised-fable5.2.md), [v3](2-local-var-revised-carbon4max.md), [v4](2-local-var-revised2-fable5.2.md) |
| Result | Plan v6: [2-local-var-revised3-fable5.2.md](2-local-var-revised3-fable5.2.md) |
| Author | Claude Fable 5.2 |
| Date | 2026-12-18 |
| Compiler state | `136dadbd`, the commit that renames ZIR to GIR. It changes names only: the line numbers cited are also those of `c79effb9`, which the earlier documents use. |
| Evidence | Reading of the sources only. Nothing was compiled or run. Every statement about behaviour is an argument from the code. Section 6 lists the programs that decide them. |

## 1. Verdict

1. **All five findings of the response are right**, by my reading of the code. V4-G3 is a defect of my
   plan v4 (the optimization A4). V4-G2 is a gap in v4's flag rule. V4-G1 is a defect of today's compiler
   that v4 built on without checking the neighbouring cases.
2. **Three of the five fixes in v5 need a correction.** The fix for V4-G3 is unsound in a loop (2.3). The
   fix for V4-G1 links a field's payload pointer to the wrong instruction (2.1). The fix for V4-G2 misses
   a third point where a place gets a new value (2.2). The fix for V4-G5a can be simpler and exact (2.5).
3. **One new gap, S1, is in every plan since v2, mine included** (section 3). An owned value that was read
   from a variable without `move` keeps a second name. An assignment to the variable destroys the value
   and makes the variable valid again, and with it the second name. The result is a use after free and a
   double destruction in code as plain as `if (opt) |v| { opt = null; consume(move v); }`. It is the most
   serious item of this round.
4. **v5 says in its header that it is verified.** It was read, as this review was. v5 also drops the list
   of assumptions that v4 had. The A4 fix shows why the list is needed: a fix that reads well can still be
   wrong. v6 restores it.
5. **The two open decisions, D1 and D2, are taken** (section 7, added at the maintainer's request). D1
   turned up a defect of my own: since v4, the permission rule for a field assignment (P3) has been weaker
   than the rule for `with`, which does the same thing today.

| Finding | My reading | In v6 |
|---|---|---|
| V4-G1, moves through payload pointers | Right. A double destruction in today's compiler. The fix needs `placeOf`, not `resolveRoot`. | Stage A0; invariant I1 |
| V4-G2, flag clearing | Right in both cases. The dispatch store of a labeled `switch` is a third case. | Flags are cleared wherever the checker makes a place new |
| V4-G3, A4 clobbers through a borrow | Right. The fix compares source order, not execution order. | A4 removed |
| V4-G4, `Dir.Iterator` | Right. | Adopted |
| V4-G5a, inline calls under `-fstrip` | Right. | Adopted; the block of an inline call is always kept |
| V4-G5b, `tail return` and `maybe_moved` | Right as an inconsistency. I see no memory error in it. | Adopted; marked as a change of verdict |
| S1, second names (new) | Not seen by either side so far. | New rule X3c |
| D1, boundary of a field assignment | Open since v4. P3 as the literal predicate is weaker than `with`. | P3 follows the long form |
| D2, raw pointer to a variable in `unsafe` | Open since v2. No safety question for safe code; three points for the compiler. | U1–U3: `@ptrCast(&place)` |

## 2. The five findings

### 2.1 V4-G1: a move through a payload pointer is recorded against the pointer

What I checked. The handler for payload pointers (`Check.zig:2986-3053`) lets a move pass through the
pointer (`owned_slot_ptrs`, lines 3018-3023). It links the result to the place of its operand only when
the result type is owned (lines 3045-3047), and a pointer type is not (`Type.zig:137-173`). `try_ptr`
(`Check.zig:3371-3395`) has no link at all. The moving load then finds no place behind the pointer and
takes the pointer instruction itself as the place (lines 2520-2527; `consumeIfAffine`, lines 1771-1795).
The value that was moved out stays `initialized`.

This is not specific to `var`. A by-value receiver takes its object by reference and loads it
(`AstGen.zig:10633`, `Sema.zig:27447-27453`), so `const b2 = opt.?.append(1);` on a constant takes the
same path today. The suite tests value captures and `move opt.?`, which go through the value forms and
are linked. I found no test with a by-value receiver on a payload or with `move p.*` on a pointer capture.
I agree with the rating: it blocks, and it belongs in stage A0.

The correction. v5 writes the link as `aliases.put(inst, root)` with `root = resolveRoot(op)`. For the
payload of a field, `op` is a field pointer. A field pointer is tied to its place through `ptr_place`
(`Check.zig:2916`) and has no entry in `aliases`, so `resolveRoot` returns `op` itself. That is the place
only if `op` happens to be the first projection of this field in the function, which `fieldPlace` uses as
the id of the place (`Check.zig:1562-1572`):

```gig
const S = struct { opt: ?unique Buf, n: u32 };   // no destructor of its own
var s: S = .{ .opt = Buf.init(a), .n = 0 };
inspect(&s.opt);                  // first projection of `s.opt`: this instruction is the id of the place
const b = s.opt.?.append(1);      // second projection: the payload pointer is linked to it,
                                  // and the move is recorded against an instruction that is no place
```

The link must go to `placeOf(op)`, which looks in `ptr_place` first.

A list of pointer forms was incomplete twice now (N1 in my second review, V4-G1 here). v6 therefore
states the property as an invariant and has the moving load assert it:

> **I1.** A move is recorded against a place: a slot, a parameter, a value, or a registered field. If the
> pointer of a moving load has no entry in `ptr_place` or `aliases` and is not itself a slot or a
> parameter, that is an internal compiler error.

A pointer form that a later change forgets then stops the compiler instead of leaving a value alive.

### 2.2 V4-G2: where a drop flag is cleared

Both cases are right.

- **Fields.** The id of a field's place is its first projection (`fieldPlace`). That instruction can sit
  inside a branch. My wording "the instruction that creates the place" pointed there. Clearing at the root
  of the place is correct, and it matches what the checker does: it calls `placeRedefined` for root
  instructions only (`Check.zig:2309-2310`).
- **Parameters of a self-tail call.** `setupSelfTailLoop` keeps the leading `arg` instructions outside
  the loop and stores the new arguments into slots (`Lower.zig:775-864`). A flag of a parameter is then
  not cleared between rounds.

There is a third case, and it shows that "root instruction, commit, loop head" is still a list. The
checker has a second point where it makes a place new today: the store that re-enters a labeled `switch`.
Sema allocates the operand slot before the loop (`Sema.zig:10426-10435`) and stores the next operand into
it at `continue :sw` (`Sema.zig:10693`). The checker re-initializes the slot at that store
(`Check.zig:2492-2497`; the comment names this case). A by-value capture is tied to the place of that
slot. So:

```gig
sw: switch (first()) {
    .a => |p| {
        take(move p);            // sets the flag of the operand's place; the drop of `p` is removed
        continue :sw second();   // the place gets a new value: the flag stays set
    },
    .b => |q| {
        if (c) take(move q);     // the drop of `q` is conditional, on the same flag
        continue :sw .done;      // with `c` false the flag is stale and the destructor is skipped
    },
    .done => {},
}
```

The slot's root instruction is outside the loop and no commit of a `var` is involved, so v5 clears
nothing here. As with N2, the effect is a destructor that does not run.

The rule that covers all cases is the one the checker already follows: **the flags of a place, and of
every place inside it, are cleared wherever the checker makes the place new.** Today that is the root
instruction (lines 2309-2310) and a re-initializing store (lines 2492-2497). Stage A adds the commit, which is
such a store. The head of the self-tail loop is the one point that only lowering knows, because lowering
creates that loop. v6 states O2 this way.

### 2.3 V4-G3: A4, and why its fix does not hold

The finding is right. `const p = &pair; pair = .{ .x = p.y, .y = p.x };` does not name `pair` on the
right, so v4's A4 allowed the value to be built in place, and the second field would be read after the
first was overwritten.

The fix in v5 requires that no borrow of `x` was emitted "prior to this statement" in AstGen
(`!local_ptr.ever_borrowed`). AstGen walks the source once, in source order. In a loop, a statement that
comes later in the source runs earlier:

```gig
var pair: Pair = .{ .x = 10, .y = 20 };
var p: &Pair = &other;
var first = true;
while (true) {
    if (!first) {
        pair = .{ .x = p.y, .y = p.x };   // S1: no borrow of `pair` earlier in the source
        break;
    }
    p = &pair;                            // S2: later in the source, earlier at run time
    first = false;
}
```

X3a accepts S1, correctly: `p` is not used after it. `ever_borrowed` is false when AstGen reaches S1. A4
builds the value in place, and `pair.y` gets the new `pair.x`. A labeled `switch` whose prongs are written
in the other order gives the same.

A sound condition has to hold for the whole function: no pointer to the variable is formed anywhere in
it. AstGen knows that only when the scope ends, after the assignment has been lowered. v6 removes A4. The
variable's storage is never a result location, and there is one store per assignment. Removing the copy
is left to the optimizer, which has the alias information that this decision needs. W5 becomes simpler
too: a temporary of a `wipe_on_drop` type always exists and is always wiped.

### 2.4 V4-G4: `std.fs.Dir.Iterator`

Right. The type holds an allocator, a descriptor and a `unique OwnedSlice(u64)`, has no `unsafe_init`
and no raw field (`lib/std/fs/Dir.gig:344-411`). `next` passes the buffer on, and the kernel is told a
fixed length of 4096 bytes. A literal with a shorter buffer is an out-of-bounds write in safe code today.
The marker is the right fix.

My own search for a second type of this kind found none. It was a filter (files that use `unsafe` and an
owned buffer, and have neither `unsafe_init` nor a raw field), not a reading of every type. The response
reports a reading of all 154 `.gig` files of `lib/std`; the number of files is right, and I take the
result as reported.

One classification, so that stage A0 is not credited with more than it does. `File.fromHandle` is a safe
public function (`lib/std/fs/File.gig:196-198`) and so is `posix.close` (`lib/std/posix.gig:467`). Safe
code can therefore already make a `File` from any number and close any descriptor. The markers on `File`,
`Dir` and `Child` stop a literal from skipping `must_consume`; they are not what keeps descriptors from
being forged. The marker on `Dir.Iterator` is a memory-safety fix.

### 2.5 V4-G5: inline calls, and `tail return`

**(a) Inline calls.** Right. `inlineCall` decides whether to keep its block from the strip setting
(`Sema.zig:7509`), so a stripped build has a different nesting for the body of an `inline fn`. v5 tracks
whether the body declares a named local. Two things speak for a simpler rule. An unstripped build always
keeps this block, named local or not, so tracking still leaves builds that differ (for example
`inline fn f() &T { return &compute(); }`). And the condition is already there: keep the block when the
call is not at compile time and not inside `@TypeOf`, and let the strip setting choose only the tag
(`Sema.zig:7512`). v6 uses that.

**(b) `tail return`.** Right that the two branches differ: `initialized` rejects a marker in tail
position (`Check.zig:2652`), `maybe_moved` does not (lines 2623-2647). I do not see a memory error. The
tail drops are emitted after the last argument and before the call (`AstGen.zig:10529-10531`), and the
conditional drop checks that nothing borrows the value. What differs is the rule the user sees: a value
owned on every path blocks `tail return`, a value owned on some paths is destroyed before the call. One
rule is better. It is a stricter verdict on programs that compile today, so it is not "no change". By a
text search, no test in the suite depends on the old verdict.

## 3. New finding S1: a second name survives the assignment

### 3.1 What a second name is

Reading an owned value without `move` does not move it. The checker ties the result to the place it was
read from, at four points: a load (`Check.zig:2526-2527`), a payload of an optional or error union
(lines 3045-3047), a payload of a union (line 2967), and a constant that is spilled to memory (line 2427).
The suite calls the result a second name: "`const b = a;` gives the value a second name"
(`alias_binding_in_branch_destroys_value_twice.gig`), "The capture `|v|` is a second name for the payload
of `opt`" (`optional_capture_in_branch_destroys_value_twice.gig`). A second name is destroyed at the end
of its scope like any binding, and the checker then marks the shared place as moved.

This is sound today for one reason: **a place that is moved stays moved for as long as its names
exist.** A use under any name is then a use after move, and a drop marker under any name finds the state.
The exemption of binding pointers from the loan check rests on the same fact.

### 3.2 What an assignment does to it

An assignment makes the place `initialized` again (O2). Every name of the old value then looks valid.

```gig
var x: unique Buf = Buf.init(a);
{
    const b = x;             // no `move`: `b` is a second name of the value in `x`
    x = Buf.init(a);         // O1 destroys the old value. X3a and X3b look for loans and find none.
    use(&b);                 // accepted: the place is initialized again. Reads the destroyed value.
}                            // `b` is destroyed: the old value, a second time. The place is marked
                             // moved, the marker of `x` is removed, the new value is never destroyed.
```

The form a user will write first is the "take":

```gig
var opt: ?unique Buf = makeOpt();
if (opt) |v| {               // `v` is a second name of the payload
    opt = null;              // O1 destroys the payload
    consume(move v);         // accepted; `consume` gets a destroyed value
}
```

and the state machine:

```gig
var state: State = .{ .reading = Buf.init(a) };
switch (state) {
    .reading => |buf| {
        state = .{ .done = buf.len() };   // destroys the old state, and `buf` with it
    },                                    // `buf` is destroyed again at the end of the prong
    .done => {},
}
```

No name is needed. An owned field that is passed by value is read where the argument stands and consumed
at the call, after the later arguments have run. (Only an identifier gets an automatic `move` at that
point, `AstGen.zig:10528`.)

```gig
consume2(s.a, blk: { s = fresh(); break :blk 1; });   // `s.a` is read, `s` is replaced, the old `s.a`
                                                      // is passed on and the new one is marked moved
```

Plain data is not affected: a load copies it, and the checker ties nothing to the place.

Why no plan has a rule for it: X3 asks whether a *pointer* to the old value may still be used. A second
name is a copy of the bytes, not a pointer, and carries no loan. v3 to v5 removed the exemption for
pointers to the variable (X2.5). The copies, and the binding pointers of the copies, still rely on "moved
stays moved". S1 is the same defect as R-G2 and N1, on the value side.

### 3.3 The rule

> **X3c.** An assignment to a place `P` is rejected while a second name of a value in a place that
> overlaps `P` may still be used. The end of the name's scope, where it would be destroyed, counts as a
> use, whatever the state of the place is then.

The last clause is needed. After `const b = x; consume(move b); x = e;` the place is initialized again,
and the marker of `b` would destroy the bytes that `b` holds: the old value, which `consume` already owns.

What the rule does to programs:

| Program | Verdict | Write instead |
|---|---|---|
| `if (opt) \|v\| { use(&v); } opt = null;` | accepted: `v` ended, and its marker destroyed the payload | |
| `if (opt) \|v\| { opt = null; consume(move v); }` | rejected | `const old = move opt; opt = null; if (old) \|v\| consume(move v);` |
| `const b = x; x = e;` in one scope | rejected | `const b = move x; x = e;` |
| the state machine above | rejected | `switch (move state)`, with an assignment to `state` in every prong |
| `x = try x.append(b)`, `x = f(move x)` | accepted: the copy is consumed before the commit | |
| `if (opt) \|*v\| { use(v); }` then `opt = null` | accepted: a pointer capture is a loan (X3a) | |

With `move`, the capture or constant owns the value and is its own place. Nothing is lost: an unmoved
capture of an owned payload already destroys the payload at the end of its block today.

The implementation uses the mechanism that X3a uses. The liveness pass treats an instruction as
something to follow only if it is a slot or its type contains a borrow or a task handle
(`Check.zig:726`). X3c adds instructions of an owned type. At a commit to `P` the checker walks the
instructions that name a place overlapping `P` (`aliases`, `ptr_place`), leaves out the slot of the
variable and the pointers into it (`local_slot_root`; these carry loans and belong to X3a), and rejects
if one of the rest is live after the commit, in normal use or by a drop marker. The entries of `aliases`
are the same on every path, because an instruction gets its entry where it is defined and the map is not
merged at joins (`Check.zig:430-433`). The walk therefore needs no path information.

Two alternatives, and why v6 does not take them:

- *Forbid reading an owned value of a variable without `move`.* Simple to say. But a `switch` on the tag
  of an owned union reads the same copy and binds nothing; the rule would have to tell a test from a
  binding, which is a new analysis.
- *Let the assignment end the names instead of rejecting.* It accepts more: `if (opt) |v| { opt = null; }`
  is then fine, because the assignment destroyed the payload and `v` is simply over. It needs a set of
  ended names per path, a check at every use, and marker removal that depends on that set. It can come
  later, as a relaxation of X3c, without changing any accepted program.

Stage B gains from X3c as well. A task can hold `&b` where `b` is a second name of a variable's value.
That pointer is a binding pointer of `b` and exempt from the loan check; X3c sees it, because the
arguments of a `spawn` are in use until the scope has ended.

## 4. Smaller points

- **"Verified".** v5's header says "Verified line-for-line against `src/` ... and all 154 files in
  `lib/std/`". Reading is what both of us did. V4-G3's fix was also read. v6 says "reading" and lists what
  is assumed (its section 12).
- **Backends.** The response reports B1 for nine backends. I had read three (LLVM, C, x86_64) and now
  two more at the lines cited (aarch64, `Select.zig:10068-10070`; wasm, `CodeGen.zig:1189`): they match.
  riscv64, loongarch, sparc64 and spirv I take as reported. The tree has a tenth code generator, `spork8`.
  It does not implement `alloc` (`src/codegen/spork8/CodeGen.zig:244` is in the list that ends in "TODO:
  implement"), so there is nothing to check there yet.
- **Stage A0 is not free of visible change.** v5 titles it "zero language-surface change". The syntax is
  unchanged. The verdicts and the behaviour are not: literals of four `lib/std` types need `unsafe`;
  programs that destroy a value twice through a payload pointer are rejected or fixed; destructors that
  are skipped today run; a stripped build rejects what an unstripped one rejects; `tail return` with a
  conditionally owned value is rejected. Each is intended. Each needs its test before the change, so that
  the difference is seen and not found later.
- **X2's list.** v5 adds `opt.?` and `(try eu)` to the mentions that are uses by name. Adopted.
- **The swap through a pointer.** v5's regression test for V4-G3,
  `const q = &p; p = .{ .x = q.y, .y = q.x };`, stays as a test of A1. Without A4 it holds by
  construction.

## 5. Plan v6 against v5

| Rule in v5 | In v6 | Section here |
|---|---|---|
| A4 with `ever_borrowed` | removed; the slot is never a result location | 2.3 |
| X2, link of payload pointers by `resolveRoot` | link by `placeOf`; invariant I1, asserted | 2.1 |
| X3a, X3b | plus X3c for second names; rule R8 | 3 |
| O2: clear at the root instruction, at commits, at the tail-loop head | clear wherever the checker makes the place new (adds the dispatch store), and at the tail-loop head | 2.2 |
| X5: track named locals of an inline call | the block of an inline call is always kept | 2.5 |
| O5, L3: `tail return` and `maybe_moved` | same rule, marked as a change of verdict | 2.5 |
| P3: the predicate of struct literals | the predicate of the long form (`with` for an owned value) | 7.1 |
| D1 and D2 open | taken; U1–U3 for a raw pointer to a variable | 7 |
| header "Verified" | "reading"; section 12 restored | 4 |

Everything else in v5 is kept: V1–V4, P1, P2, P4, P5, A1–A3, W5, X1, X4–X6, L1–L4, O1, O3, O4, O6, C1–C3,
the four `unsafe_init` markers, and the stages.

## 6. What a test must confirm

Nothing here was run. In order of what depends on them:

1. **V4-G1 today.** `const b2 = opt.?.append(1);` on a constant `?unique Buf`, and
   `if (opt) |*p| consume(move p.*);`: the destructor runs twice, or the compiler rejects. Then the field
   form of 2.1, with an earlier `&s.opt` in the same function.
2. **S1.** The four programs of 3.2 are rejected under X3c. The accepted rows of the table in 3.3 compile,
   and each destructor runs once. This needs stage A; the argument can be tested earlier on the checker
   alone, by a unit test that re-initializes a slot between a load and its use.
3. **The stale flag of 2.2**: the labeled `switch` with `c` false. Both payloads must be destroyed. Today,
   by my reading, the second is not.
4. **The loop of 2.3** under v5's A4 prints `20 20` instead of `20 10`. Under v6 there is nothing to test
   except that the swap is right.
5. **V4-G5a**: `inline fn` that returns `&inner`, stripped and not, gives the same verdict.
6. **V4-G5b**: the suite has no program that needs a conditional drop before a `tail return`.
7. **The cost of X3c**: owned values become liveness holders. The size of the liveness sets grows with
   their number; compile time on `lib/std` shows whether that matters.

## 7. Addendum: the open decisions D1 and D2

Both were listed as open, "none blocks stage A", in v4, v5 and in v6 as first written. The second response
endorsed option L for D1 and did not discuss D2. The maintainer asked for both to be part of the plan. They
are now P3 and U1–U3 of v6. This section gives the reasons.

### 7.1 D1: which boundary a field assignment has

What the code does today:

- A struct literal is checked by `gigRequireSafeContainerInit` (`Sema.zig:36954-36969`): `unsafe` is
  required for a type with `unsafe_init`, and, outside the defining file, for a type with a field that
  exposes a raw pointer (`hasExposedRawPtr`, `Type.zig:216`).
- `with` calls the same function (`Sema.zig:36707`) and then a second test (lines 36708-36716): outside
  the defining file, `unsafe` is required if the type contains a raw pointer at any depth
  (`containsRawPtr`, `Type.zig:176`).

So there are two boundaries today, one for building a value and a stricter one for changing it. v3 gave
assignment four conditions of its own. v4 replaced them by the literal predicate (option L), and v5 and
v6 kept that. My second review argued that assignment and a literal differ "in convenience, not in what
can be broken". **That is wrong in one case**, and the case is the reason for the stricter rule of `with`:

```gig
// ring.gig
const Buf = struct { ptr: [*]raw u8, len: usize };     // not public, and closed by its raw field
pub const Ring = struct {
    buf: unique Buf,                                    // `Ring` itself has no raw pointer field
    head: usize,                                        // relied on below: head < buf.len
    pub fn init(a: Allocator) !unique Ring { ... }
    pub fn deinit(self: unique Ring) void { ... }
    pub fn peek(self: &Ring) u8 {
        return unsafe blk: { break :blk self.buf.ptr[self.head]; };
    }
};

// main.gig
var r = try Ring.init(a);
r.head = 1 << 40;      // P3 of v4 to v6: allowed. `Ring` has no `unsafe_init` and no raw pointer field.
_ = r.peek();          // an out-of-bounds read, with no `unsafe` in main.gig
```

A literal cannot do this: `main.gig` has no way to get a `Buf`, and it cannot take one out of a `Ring`,
because a value with a destructor does not give up a field. `with(move r, .{ .head = 1 << 40 })` is
rejected today by the second test. A field assignment is `with` in another notation, so it must not be
allowed where `with` is not. The author of `Ring` could have declared `unsafe_init`; the point is that the
language protects this type today, and a plan for `var` should not take that away in passing.

The decision: **a field assignment is allowed where its long form is allowed.** For an owned value that is
`with`; for a plain value, whose fields can all be copied, it is a literal. No predicate is new and none
is changed. `with` and the commit share one function.

What it costs: outside the file that defines it, an owned value whose type holds a raw pointer somewhere
(an allocator, an owned buffer) cannot be changed field by field. `conn.bytes_sent += n` works in the
file of `Conn` and is a method call elsewhere. That is what `with` requires today, and what v1 proposed
(its rule I2).

Not taken: option L for all three operations (it relaxes `with` and opens the case above); option E, a
type with a destructor closed outside its file (it rejects literals that compile today; it can be proposed
on its own, and this plan does not need it).

### 7.2 D2: a raw pointer to a variable in `unsafe` code

What the code does today:

- A safe reference and a raw pointer never convert into each other implicitly (`Sema.zig:30440-30444`).
  Every pointer cast requires `unsafe` (`Sema.zig:22276`). A cast that drops `const` needs `@constCast`
  (`Sema.zig:22591`).
- `lib/std` has 64 uses of `@constCast`; 54 are applied to the address of a local (text count). They are
  one idiom: a constant is used as a buffer and written through a raw pointer
  (`lib/std/crypto/Sha1.gig:61-62`: `const cell ... = ...; const w: [*]raw u32 =
  @ptrCast(@constCast(&cell.items));`). Without `var` there is no other way to get a writable local.
- The checker gives a function that contains a raw operation no inferred return summary
  (`Check.zig:3730`) and otherwise does not follow raw pointers.

In v2 to v6 as first written, `&x` is always `&T`. `unsafe` code would keep the idiom, now on a variable,
and V3 would report that variable as never assigned. So the idiom would stay on constants: the one place
where today's code writes to something the compiler was told will not change.

The decision: **`@ptrCast(&place)` in `unsafe` code, with a mutable raw pointer as the result, yields a
raw pointer to the variable** (U1). The checker does not follow it (U2). The author keeps the rules that
the checker keeps for safe code (U3).

Why this form:

- *Not an implicit conversion* (`const w: [*]raw u32 = &words;`). It would be the first step from a safe
  reference to a raw pointer without a cast.
- *Not a new builtin or operator.* The cast is already the marked place where the two kinds of pointer
  meet; AstGen already peels cast chains down to their operand (`AstGen.zig:9238`).
- *Not tracked by the checker.* A raw pointer can be stored, passed on and cast to an integer. A loan on
  it would be right only sometimes, which is worse than a stated obligation.

For safe code nothing changes, so this is not a question of memory safety in the sense of the other
findings. Three points do matter for the compiler, and v6 lists them in its section 11:

1. The same cast with a *safe* reference as its result must stay a tracked borrow. Otherwise
   `const r: &U = @ptrCast(&x);` is a reference without a loan, and an assignment to `x` passes X3a.
2. The checker must not link the raw pointer to the place by accident. Its branch for casts treats a
   `ptr_cast` of an `alloc` with the same child type as the binding pointer of a constant
   (`Check.zig:3010-3012`), and `@ptrCast(&x)` to `*raw T` has exactly that shape.
3. A read of a variable must be a load from its storage, so that safe code sees what was written (U2.3).

A follow-up that stage A makes possible and does not require: the 54 sites in `lib/std` can become
`var` with `@ptrCast(&...)`, and no constant is written any more.
