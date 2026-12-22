# Simpler Gig without new trust: a safety-first revision of proposal 1

| | |
|---|---|
| Revises | [1-simpler-language-carbon4max.md](1-simpler-language-carbon4max.md), Gemini's review of issue `UBIDECO/gig#2` |
| Related | [2-local-var.md](2-local-var.md), local `var` and the `while` step clause. Section 5 says how the two fit. |
| Author | Claude Fable 5.2 |
| Date | 2026-12-18 |
| Compiler state | `c79effb9` |
| Evidence | Reading of the sources only. Nothing was compiled or run. Section 9 lists what is assumed. |

> **Implementation Status (`src/`):** Fully implemented across Stages 0, 1, 2a, 2b, and 3 (`F1`–`F3`, `F6`–`F14`). Exact compiler behavior where `src/` refines or extends this proposal:
> - **Coexistence with Proposal 2:** `F2` (`..@splat(v)`), `F3` fold (`Stages 1, 2a, 2b`), `var`, `while (cond) : (step)`, and `**` all coexist.
> - **Exact thresholds:** `F1` unrolls up to `256` for non-plain/affine inputs and emits a `Stage 2a` runtime loop above `64` for plain elements with no upper bound (unlimited at `comptime`). `F3` unrolls up to `64` (`256` when moving an owned input array) and uses `Stages 2a/2b` runtime slot loops otherwise (unlimited at `comptime`). `F6` aggregate `join` supports up to `256` handles.
> - **`.wipe_on_drop` (`F11`):** Supported on non-`packed` `struct` **and** `union` types without `deinit`; `Lower.emitWipePlace` volatile-zeros pointer-backed `const` and `var` slots (unnamed rvalue temporaries/parameters without a local slot are not wiped).
> - **Type options (`F14`):** `@typeInfo(T)` exposes `.options: TypeOptions` on `.@"struct"`, `.@"union"`, and `.@"enum"`. See [gig-migration.md](../gig-migration.md) and [gig-keywords.md](../gig-keywords.md).

The issue asks for less boilerplate in numeric and concurrent code. The first proposal answers with new
syntax and, in several places, new behaviour in the checker, the lowering and the scope runtime. This revision
keeps the ergonomic gain and changes how it is obtained: almost every feature is now *defined as a rewrite
into Gig that is legal today*. Where that is not possible the feature is staged behind an explicit rule list,
or removed.

## 1. Ground rules

Every feature below obeys these six rules. A feature that could not be made to obey them is in section 7.

- **G1. Rewrite first.** A feature is defined by a rewrite into today's Gig. Its safety is the safety of the
  rewritten program, and the checker needs no new rule. A faster lowering is allowed only if it accepts
  exactly the same programs.
- **G2. New checker logic is staged.** Where G1 cannot deliver (state that survives a loop back-edge), the
  feature is a separate stage with a closed rule list and its own tests.
- **G3. A scope exit stays one of two kinds.** Reaching the end of the scope's own block, or a `break` to that
  block's own label, drains. Every other exit cancels and then drains. No feature adds a third kind or moves
  a construct from one kind to the other.
- **G4. No dependence on the unsafe runtime.** No feature requires a change in `std.lang.Scope` or `Region`.
- **G5. Ownership moves only where the source says `move`.** No feature copies an owned value or consumes one
  implicitly.
- **G6. `unsafe` stays delimited.** The unsafe region is always enclosed in brackets that can be searched for.

## 2. Overview

| # | Feature | Decision | Stage | Change in `Check.zig` |
|---|---|---|---|---|
| F1 | Array-producing `for` | Kept, defined by unrolling | 1 (loop form: 2a) | none |
| F2 | Spread `..x` and `..@splat(v)` in array literals | Kept; owned elements need `move` | 1 | none |
| F3 | Fold: `for (acc = init; xs) \|x\| body` | Kept; the body's value is the next state | 1, 2a, 2b | none, none, 4 rules |
| F6 | `join` of a tuple or array of handles | Kept, defined by rewrite; it never cancels | 1 | none |
| F7 | `with`: update expressions are evaluated first | Kept | 1 | none |
| F8 | `unsafe(expr)` | Replaces `unsafe <expr>` | 1 | none |
| F9 | `(A, B)` tuple type sugar | Kept, cosmetic | 1 | none |
| F10 | `frozen` receiver auto-borrow | Kept | 1 | none |
| F11 | `.wipe_on_drop` types | Kept with a stated limit | 3 | none (`Lower.zig`) |
| F12 | Unannotated function to annotated function pointer | Narrowed to a signature rule | 3 | none (`Sema.zig`) |
| F14 | Type options in the type header, e.g. `struct(.must_consume)` | New; the marker declarations in type bodies keep working and warn | 1, as its own change | none (`Parse`, `Sema`) |

F4 (scan: a fold that also produces an array) and F5 (`while` with a state list) were in an earlier draft
and are removed. Local `var` from proposal 2 covers both without new syntax. Section 7 gives the reasons, and
P6 in section 5 shows how the same code is written. The numbers F4 and F5 are not reused.

Stages:

- **Stage 0**: groundwork, no language change (section 3).
- **Stage 1**: frontend and Sema only. Every construct is expanded before the checker sees it. `Check.zig`
  and `Lower.zig` are not touched. The library changes only where F14 respells declarations.
- **Stage 2a**: run-time loops whose carried state is plain data. Expected to need no checker rule.
- **Stage 2b**: run-time loops that carry owned values. Four checker rules; needs a review round of its own.
- **Stage 3**: independent items that can wait.

## 3. Stage 0: groundwork

1. **Guard the array helpers in `std.mem`.** `arrayWith`, `arrayGenerate`, `arrayGenerateCtx` and
   `arrayFromSlice` (`lib/std/mem.gig:2793-2862`) copy elements through raw pointers. Three of them start with
   `@splat`, which rejects owned elements (`Sema.zig:23811`). `arrayWith` has no such start: it reads the array
   back out of a scratch struct that still owns it. Add a `comptime` check to all four that rejects an owned
   element type. After F1 they are rewritten without `unsafe` (section 6).
2. **Test an early exit inside an aggregate literal.** `.{ try a(), try b() }` with owned elements: when `b`
   fails, `a`'s value must be destroyed exactly once. Array literals are built in place
   (`AstGen.zig:2073`), so this question exists today. F1 does not depend on the answer (rule A3), but the
   language does.
3. **Test `with` on an owned field.** `with(move s, .{ .buf = new })`: the old `s.buf` must be destroyed
   exactly once.
4. **Document the value-producing scope.** `scope(io) blk: { ...; break :blk v; }` drains. The same `break`
   to a label *outside* the scope cancels. The issue describes the second form as the normal one.
5. **Fix two unrelated defects** named in the first proposal: tuples with a `unique` element on `-ofmt=c`,
   and `"ab" ** 3`.
6. **Settle the ownership of `for` captures**, an open item in `PLAN.md`. This revision uses rule A4.

## 4. Stage 1 features

### F1. Array-producing `for`

```gig
const limbs: [16]u32 = for (a.limbs, b.limbs) |x, y| x + y;
```

A `for` produces an array when its value is used, it has no `else` and it has no state list (F3). Every input
is an array, a reference to an array, or a range with compile-time bounds, and all have the same length `N`.
A slice input, or a body of type `void`, is a compile error.

**Meaning.** The rewrite for `N = 2`:

```gig
arr: {
    const in_a = a;                       // inputs are evaluated once, left to right
    const in_b = b;
    const x0 = in_a[0];
    const y0 = in_b[0];
    const e0 = BODY;                      // BODY with x, y standing for x0, y0
    const x1 = in_a[1];
    const y1 = in_b[1];
    const e1 = BODY;
    break :arr .{ e0, e1 };               // `move e0`, `move e1` when the element type is owned
}
```

**Rules.**

- **A1.** `N` is known at compile time. Differing lengths are a compile error, not a run-time check.
- **A2.** An unlabeled `break` or `continue` whose nearest loop is this `for` is a compile error. `return`,
  `try` and a labeled exit to an outer block are allowed.
- **A3.** Element values are held in the bindings `e0 .. e(N-1)` until all exist. If element `k` fails, the
  earlier ones are destroyed by their own drop scopes, like any binding. Nothing new is needed in `Lower.zig`,
  and the result is never partly initialised.
- **A4.** A by-value capture of an owned element requires the input to be written `move arr`. The rewrite is
  then one destructuring, `const x0, const x1 = move arr;`. Without `move` it is a compile error. To read
  owned elements without consuming them, iterate a range and borrow: `for (0..N) |i| f(&arr[i])`.
- **A5.** Pointer captures (`|*x|`) are not allowed in this form.
- **A6.** A `spawn` in the body gives `[N]Task(R)`. The handles are subject to the existing rules: they cannot
  leave their scope, and each must be joined or dropped.
- **A7.** The compiler may emit a loop instead of the unrolled form only when the element type is plain data
  (not owned, no borrow, no task handle) and no input is moved. That is stage 2a. In all other cases it
  unrolls, with an implementation limit on `N` (suggested: 256) and a compile error above it.
- **A8.** An element may borrow data that outlives the expression. An element that borrows a capture or a
  local of the body is rejected by the existing check on block results ("reference to local stack allocation
  escapes its enclosing scope", `Check.zig:1873`), because the rewrite declares them inside the block `arr`.

**Why this is safe.** The checker sees `N` bindings and one array literal. There is no back-edge, no storage
that is written twice, and no partly built array.

**Comptime.** The rewrite uses no raw pointer, so it evaluates at compile time. This removes the
`arrayGenerate` limitation recorded in `doc/stdlib-porting.md`.

### F2. Spread in array literals

```gig
return .{ .limbs = .{ v & LIMB_MASK, v >> LIMB_BITS, ..@splat(0) } };
```

- `..x`, with `x` of type `[M]T` and `M` known at compile time, stands for the elements `x[0] .. x[M-1]`. `x`
  is evaluated once, in its position.
- **B1.** If `T` is owned, the form is `..move x`, and the rewrite is one destructuring. `..x` of an owned
  array is a compile error (G5).
- **B2.** `..@splat(v)` takes its length from the result type. At most one per literal; the remaining length
  must not be negative. `v` must not be owned: the existing `@splat` rule applies unchanged.
- The `inline for` segments of the issue are not included. `..(for (0..7) |i| e)` says the same with F1 and
  F2 and adds no third form.

### F3. Fold

```gig
// the body's value is the next state; the loop's value is the last state
const sum = for (acc: u64 = 0; xs) |x| acc + x;
```

The state list is the first part of the header, separated from the inputs by `;`. Each entry is
`name: T = init` or `name = init`. What follows the `;` is today's header, unchanged. Only `for` takes a
state list. `while` is not changed by this proposal.

With several state variables the body yields a tuple in declaration order, and so does the loop. An `else`
after the loop is evaluated with the last state in scope and becomes the loop's value. An unlabeled
`break v` leaves the loop with the value `v`.

**Model.** Between iterations each state variable lives in a hidden slot. An iteration starts by moving every
slot into an ordinary immutable binding with the declared name. The body and `else` see only
these bindings, so every existing rule applies to them: reads, borrows that end with their expression,
`move`, and destruction at the end of the iteration if the value is still owned. When the body has produced
its value, the bindings, regions and scopes of the iteration have ended. Only then is the value stored into
the slots. A slot is full between iterations and empty during one.

**Stage 1 form.** When the number of iterations is known at compile time and within an implementation limit
(suggested: 64), the loop is unrolled and there are no slots at all:

```gig
const s0: T = init;
const s1: T = it: { const acc = s0; const x = xs[0]; break :it BODY; };   // `move s0` when T is owned
const s2: T = it: { const acc = s1; const x = xs[1]; break :it BODY; };
// value: s2
```

This is the `s0 .. s15` chain that `decaf448` writes by hand today, produced by the compiler.

**Rules for every stage.**

- **S1. State carries no origin.** The type of a state variable contains no borrow, no region handle and no
  task handle (`!containsBorrow and !containsTaskHandle`, the predicates the checker itself uses to decide
  whether a value has an origin). A loop over a shrinking slice carries an index instead. Section 8 says how
  this can be relaxed later.
- **S2.** Initial values are evaluated once, left to right, before the inputs and before the first
  iteration. An owned initial value is written with `move`.
- **S3.** State names are visible in the body and `else`, and nowhere after the loop.
- **S4.** An unlabeled `continue` in a loop with state is a compile error: it supplies no next state.
- **S5.** A `scope`, `region` or `defer` opened in the body ends before the next state is stored. This follows
  from the model. Stage 2 adds a check for it.
- **S6.** On `break v`, `return`, a failing `try` or a labeled exit, the iteration's bindings are destroyed by
  their own drop scopes. Enclosing scopes are cancelled and drained exactly as for any early exit today.
- **S7.** A body may `spawn` into a scope that encloses the loop. Such a task cannot borrow a state binding:
  the binding is declared inside that scope, and the existing rule rejects it (`Check.zig:2767`). A scope
  opened inside the body may lend the binding to its tasks, because it ends before the iteration does (S5).
- **S8. `while` and the step position stay free.** Zig has `while (cond) |x| : (step)`, where `step` runs
  after each iteration. Gig rejects it today (`test/gig/zero_zig_compat/reject_while_continue_expr.gig`), and
  proposal 2 plans to bring it back together with local `var`. This proposal changes nothing in `while` and
  does not use the position after a loop header. The parser code that rejects `:` there is not touched, and
  the test keeps its diagnostic.
- **S9. Header grammar.** A state list is present when the parentheses of a `for` header contain a `;` at
  their own nesting level. A state name is not in scope in the initial values, may not shadow an outer name
  (existing rule) and may not be `_`.

### F6. `join` of a tuple or an array of handles

```gig
const r_base, const r_point = try join .{
    spawn Element.scalarMulBaseIo(base_scalar, io),
    spawn Element.scalarMulIo(point, point_scalar, io),
};
```

**Meaning.** The rewrite:

```gig
jn: {
    const h0, const h1 = HANDLES;                       // the operand, evaluated first: every task is spawned
    const r0 = (join h0) catch |e| break :jn e;         // plain `join h0` if the result is not an error union
    const r1 = (join h1) catch |e| break :jn e;
    break :jn .{ r0, r1 };
}
```

If no element result is an error union, the value is the tuple (or array) of results. If at least one is, the
value is an error union of the merged error set and the tuple of payloads, and the first error in index
order ends the sequence.

**Rules.**

- **J1.** The construct is only its rewrite. After an error, handles not yet joined are dropped by their drop
  scopes, which detaches them (`TaskRef.deinit`), and results already taken are destroyed by theirs.
- **J2. `join` never cancels.** Cancellation happens when the error leaves the scope through `try`, by the
  existing exit path. With `catch`, the detached tasks keep running and are drained at the end of the scope,
  as for any dropped handle today. The first proposal asked `join` to cancel the scope. The flag is set once
  and never cleared (`lang.gig:1957`), so code after a `catch` would run in a scope that is cancelled for
  good.
- **J3.** Neither a handle whose result is `must_consume` nor such a result can be dropped. If any other
  element can fail, the existing linearity check rejects the rewrite. The diagnostic should suggest joining
  one by one.
- **J4.** Handles cannot leave their scope; the existing check applies to each `join`.
- **J5.** The length is known at compile time, with the limit of A7.

### F7. `with`: update expressions are evaluated first

```gig
return with(move self, .{ .bytes_sent = self.bytes_sent + n });
```

- **U1.** The update expressions are evaluated left to right, and then the target is consumed. Today the
  order is the reverse (`AstGen.zig:1223`).
- **U2.** An update expression may read or borrow the target. A borrow that would still be alive in the
  result is rejected by the existing move-while-borrowed check when the target is then consumed.
- **U3.** An update expression may not move the target or a part of it. Consuming a partly moved target stays
  an error. This is listed so that nobody relaxes the partial-move rule to make such code compile.
- **U4.** If an update expression fails, the target has not been consumed yet and stays owned by its binding.

Not included: `+=` inside `with`, and index or slice updates in `with`. See F13 for the library alternative.

### F8. `unsafe(expr)`

`unsafe(expr)` stands for `unsafe blk: { break :blk expr; }`. The region is enclosed in parentheses and can be
searched for (G6). The brace-less `unsafe <expr>` of the first proposal is not included: its extent would
depend on operator precedence.

### F9. `(A, B)` as a tuple type

`(A, B)` in a type position stands for `struct { A, B }`. `(A)` remains grouping. This has no effect on
safety. State lists (F3) are declarations inside a loop header, before the `;`, not expressions, so the two
do not meet.

### F10. `frozen` receiver auto-borrow

`master_sk.tweakAdd(&tweak)` is accepted when `master_sk` is a `frozen T` binding and the method takes
`self: &T`. The coercion from `&frozen T` to `&T` already exists (`Sema.zig:30466`). The change is to take the
receiver's address by the path used for plain values. No new temporary and no new lifetime rule.

The same convenience for `spawn` arguments is not included (section 7).

### F14. Type options in the type header

Eight names inside a type's body change how the compiler treats the type. None of them exists in Zig 0.17.1.
They are ordinary declarations, so a misspelled one is an unused constant and the type silently loses the
property. A `...Requires...` constant without its marker function is silently ignored too.

The options move into the header of the type:

```gig
struct(.must_consume, .interior_mutable) { ... }
struct(.must_consume = must_join, .unsafe_init) { ... }     // a value is any comptime expression
packed struct(u32, .must_consume) { ... }                    // after the existing backing type
union(enum, .interior_mutable) { ... }
```

| Today, in the type body | Header option |
|---|---|
| `pub const must_consume = true;` | `.must_consume` |
| `pub const interior_mutable = true;` | `.interior_mutable` |
| `pub const unsafe_init = true;` | `.unsafe_init` |
| `pub unsafe fn unsafeSend() void {}` | `.unsafe_send` |
| the same, with `pub const SendRequiresSend = T;` | `.unsafe_send_if_send = T` |
| `pub unsafe fn unsafeSync() void {}` | `.unsafe_sync` |
| the same, with `pub const SyncRequiresSync = T;` | `.unsafe_sync_if_sync = T` |
| the same, with `pub const SyncRequiresSend = T;` | `.unsafe_sync_if_send = T` |
| (new, see F11) | `.wipe_on_drop` |

`std.mem.OwnedBox` before and after:

```gig
return struct {                                   // today
    pub const unsafe_init = true;
    pub const SendRequiresSend = T;
    pub unsafe fn unsafeSend() void {}
    pub const SyncRequiresSync = T;
    pub unsafe fn unsafeSync() void {}
    ptr: *raw T,
};

return struct(.unsafe_init, .unsafe_send_if_send = T, .unsafe_sync_if_sync = T) {
    ptr: *raw T,
};
```

`deinit` stays a function: the compiler calls it. `unsafeSend` and `unsafeSync` were never called; they
only had to exist.

**Rules.**

- **H1. Grammar.** An item that starts with `.` and a name is an option. A type cannot start that way, so
  `packed struct(u32)`, `enum(u8)` and `union(enum)` keep their meaning. No keyword is added.
- **H2.** An unknown option name is a compile error, and so is an option on a kind of type where it has no
  meaning.
- **H3.** A bare `.name` means `true`, or an unconditional promise for `.unsafe_send` and `.unsafe_sync`.
  `.name = expr` takes a comptime `bool`, or a type for the `_if_` options. An `_if_` option includes the
  promise it restricts. Both `_sync_if_` options may be given; both conditions must then hold, as today.
- **H4. The old spellings keep working, and warn.** A type that uses one of the eight old declarations has
  the property exactly as today, and the compiler prints a warning that names the header spelling. The
  build does not fail. The old spelling must keep its effect: a warning does not stop the build, so a
  marker that was only reported and then ignored would silently make the type less restricted.
- **H4a. Both spellings on one type.** The type has every restriction that either spelling states: flags
  are or-ed, and every condition from either spelling must hold.
- **H4b. Warnings are new.** The compiler has no warning today, only errors and notes. F14 needs a message
  kind that is printed and does not fail the build, and a compiler flag that turns these warnings into
  errors, so that the library and the tests can be kept free of old spellings.
- **H5. Reflection sees one answer.** `@typeInfo` shows the options of a type, whichever spelling it uses.
  `@hasDecl(T, "unsafe_init")` and `T.unsafe_init`, and the same for the other seven old names, also answer
  from the options when `T` uses the header spelling, and warn. Without this, generic code that still asks
  the old way would hear "no marker" for a migrated type. Two library checks ask that way today
  (`lib/std/lang.gig:1514`, `lib/std/mem.gig:2001`); they move to `@typeInfo` in the same change.
- **H6. The meaning does not change.** Each option feeds the same functions in `Sema.zig` as today
  (`gigTypeIsMustConsume`, `gigTypeHasUnsafeInit`, `gigTypeHasInteriorMutability`, `gigValidateSend`,
  `gigValidateSync`). Only where they read the answer changes. The existing tests keep their diagnostics.
- **H7.** Every unchecked promise keeps the word `unsafe` in its name (G6).

**Size.** 61 declarations in `lib` and 23 in `test/gig`; the change is mechanical.

**Not covered.** The compiler also recognises a two-field struct whose fields are named `ptr` and `vtable`
(`gigIsStatelessSyncAllocatorVal`, `Sema.zig:37070`). That is a naming convention on library types and
deserves the same treatment later. The names the compiler calls in `std.lang` (`Scope.init`, `spawnTask`,
`drain` and others) are the ordinary contract between a compiler and its runtime and stay as they are.

## 5. Stage 2: run-time loops with state

Stage 1 covers loops whose length is a small compile-time constant. Stage 2 lifts that limit: a fold over a
slice, over a range with run-time bounds, or over more steps than the unrolling limit runs as a loop.

```gig
const total = for (acc: u64 = 0; slice) |x| acc + x;
const r = for (acc: Element = .identity; 0..n) |_| acc.dbl();
```

The syntax is that of stage 1. The model and rules S1 to S7 of section 4 apply unchanged. What differs is
that slots now exist.

### Stage 2a: plain state

Condition: no state variable is owned. F1 emitted as a loop (A7) belongs here too: its element type is
plain data.

The slots are then plain storage that compiler-generated code writes once per iteration. Every run-time `for`
already has such a slot for its index (`AstGen.zig`, `forExpr`). Plain values have no place state and, by S1,
no origin, so the checker has nothing to track.

One check is added as a guard against a wrong lowering: at `repeat`, a `region` opened inside the loop must
not be active. The same check exists for `scope` (`Check.zig:3599`).

### Stage 2b: owned state

```gig
const out = for (buf = move init; 0..n) |i| step(move buf, i);
```

Sema marks the slots and the store of the next state with marker instructions, so that the checker does not
have to recognise them. The checker rules:

- **L1. A slot is always in a definite state.** It is `initialized` at loop entry, `moved` directly after the
  start of an iteration, and `initialized` again after the store. The store is always into an empty slot, so
  nothing is destroyed at the store and a slot never needs a drop flag.
- **L2.** The store of the next state is the only write to a slot, and it comes after the bindings of the
  iteration have ended (S5).
- **L3.** The state *binding* is an ordinary owned binding of the loop body. Moves, borrows, destruction on
  every exit and drop flags work as for any owned local declared in a loop body today.
- **L4.** The existing two passes over a loop body (`Check.zig:3575`) are enough. By L1 the slot state at the
  back-edge equals the state at entry, and by S1 no origin flows through a slot.

Why not the self-tail-loop machinery, as the issue suggested: `setupSelfTailLoop` (`Lower.zig:775`) runs
after the checker, and the checker verifies the *call* it replaces. An inline loop has no call to verify.

### Fit with proposal 2 (local `var` and the `while` step clause)

Proposal 2 brings back a restricted local `var`, assignment, and `while (cond) : (step)`. This proposal is
written so that it can land before or after it.

- **P1. Nothing is taken.** `var`, `=`, the compound assignments and the `: (step)` position are not used
  here (S8).
- **P2. A state name is not a `var`.** It is an immutable binding inside an iteration. Assigning to it is an
  error, also when `var` exists. Only `for` has a state list, and `for` has no step clause, so the two never
  meet.
- **P3. A body may mutate outer `var`s** under proposal 2's own rules. The unrolled form and the loop form
  run the body copies in the same order, so they behave the same.
- **P4. With `var`, stage 2 becomes a rewrite like stage 1**, and rules L1 to L4 are not needed:

  ```gig
  // for (acc: T = init; xs) |x| BODY
  fold: {
      var slot: T = init;
      for (xs) |x| {
          const acc = slot;            // `move slot` when T is owned
          slot = BODY;
      }
      break :fold slot;
  }
  ```

  Its safety is then that of proposal 2 (its rules B2, O2, O3 and L2). So: do stage 1 now, and decide stage 2
  after proposal 2. If proposal 2 is adopted, stage 2 is this rewrite. The standalone rules of stage 2a and
  2b are for the case that it is not.
- **P5. S1 can be relaxed then.** Proposal 2 makes the checker iterate a loop to a fixed point (its L3). With
  that, state that carries a borrow no longer needs to be excluded.
- **P6. Scan and `while` with state are written with `var`.** An earlier draft had a scan form (F4) and a
  `while` with a state list (F5). Both are removed (section 7): with `var` they need no syntax of their own.

  A scan is F1 with the carried value in an outer `var`. This works for every element type, owned ones
  included, because F1 builds the array and the `var` holds only the carry:

  ```gig
  var carry: u64 = 0;
  const limbs = for (b, win) |bi, wi| row: {
      const m = mac32(a_i, bi, wi, carry);
      carry = m.carry;
      break :row m.lo;
  };
  ```

  The copies of the body run in source order (P3), so `carry` passes through them as through hand-written
  statements.

  A loop with an open condition is the ordinary `while`:

  ```gig
  var i: usize = 0;
  var acc: Element = .identity;
  while (i < limit) : (i += 1) acc = acc.dbl();
  ```

  F3 is then a shorter spelling of `var acc: T = init; for (xs) |x| acc = BODY;`. It stays because its
  stage 1 form needs nothing from proposal 2.

## 6. Stage 3 and library items

### F11. `.wipe_on_drop`

A struct may be declared `struct(.wipe_on_drop) { ... }` (F14). Where `Lower.zig` expands the destruction of
a *place* of that type, it appends a zero fill of the place that the optimiser may not remove.

- **W1.** The fill is emitted only on the path where the value is destroyed in that place, under the same
  condition (including a drop flag) as a destructor call. It is never emitted at a `move` and never for a
  slot whose value was moved out. The storage is dead at that point, so the write cannot be observed.
- **W2.** Such a type must not declare `deinit`. A destructor receives its value by copy
  (`Lower.zig:178`), so wiping inside it clears the copy and a second copy would remain in its frame. Fields
  are destroyed first, in the usual order.
- **W3. Stated limit.** Bytes left behind by earlier moves are not wiped, and neither is storage that library
  code destroys by hand (a task block, a container buffer). Complete coverage needs moves that do not copy,
  which is the open in-place work of phase 6. Until then a secret that must not be copied belongs in an
  owned box, so that a move copies only the pointer.

The manual `deinit` bodies in `decaf448` wipe only the destructor's copy. W1 is already stronger than that.

### F12. Unannotated function to annotated function pointer

A direct call of `fn asBytes(self: &PublicKey) &[56]u8` needs no annotation today: the checker takes the
dependency from the body, or from all arguments (`Check.zig:1941`). Nothing changes there.

The remaining gap is the coercion to a pointer type that carries `region(self)` (`Sema.zig:30298`). The first
proposal closes it by writing `region(p)` into the function's type. That makes the checker trust a rule in
Sema about which parameters can carry a borrow. This revision does not change the function's type. It allows
the coercion when all three hold:

- **R1.** Exactly one parameter `p` has a type that can carry an origin. Every other parameter type contains
  no borrow, no region handle, no task handle and no raw pointer.
- **R2.** The target type names `p` in `region(...)`.
- **R3.** The pointee of `p` cannot hold a borrow, or the target type also names `p.*`.

R1 uses one predicate, shared with the checker's fallback, so that the two cannot drift apart. Under R1 the
result can only come from `p` or from static memory, whatever the body does.

This item has little value (accessors used as function pointers are rare) and can be left out.

### F13. Library

- `OwnedSlice(T).setSlice(self: unique Self, offset: usize, vals: []T) unique Self`: panics when out of
  bounds, and is available only for an element type that is not owned.
- A redaction helper in `std.crypto` for the formatter boilerplate.
- After F1: `arrayGenerate` becomes `for (0..N) |i| f(i)`, `arrayWith` becomes
  `for (0..N) |k| if (k == i) value else a[k]`, and `arrayFromSlice` becomes `for (0..N) |k| source[k]`.
  `Scratch` and four `unsafe` blocks leave `std.mem`, and the helpers work at compile time.
- A bounded-wave helper in `std.Io`, written with F1, F3 and F6 (section 8 shows the pattern).

## 7. Removed, and why

| Removed | Reason |
|---|---|
| `scope(io) spawn(W) for` | In the first proposal's form the `try` is outside the scope, so an error leaves by normal completion and nothing is cancelled (G3). It has no result type for slices, the issue's own case. F1, F3 and F6 express bounded waves with ordinary `spawn` (section 8). |
| Reuse of `W` stack-allocated task blocks | A rewrite of the unsafe runtime (G4). Every release path unmaps the block (`lang.gig:2698`), and the kernel writes `tid_word` after the task's function has returned (`lang.gig:2561`). If wanted, it is a runtime project with its own review. |
| Unlabeled `break v` out of `scope`, `region`, `unsafe` | Inside a loop, `continue` would cancel and `break v` would drain (G3). `scope(io) blk: { ... break :blk v; }` exists and costs no extra line. |
| `{ ...; expr }` tail expressions | As in the first proposal: grammar and unused-value checking. |
| `unsafe <expr>` without brackets | G6. Replaced by F8. |
| `join` that cancels the scope | Replaced by J2. |
| `loop` keyword | New reserved word; two functions and two bindings in `lib/std/hash` use the name. Counted loops are F3 over a range. Other loops are `var` and `while` of proposal 2. |
| Scan, a fold that also produces an array: `for (c: u64 = 0; b, win) \|bi, wi\| => .{ elem, next }` (F4 of an earlier draft) | It needed a second body form (`=>`) and a pair as the loop's value, all for one pattern: the limb-and-carry chain. With local `var` (proposal 2) that pattern is F1 plus an outer `var`, with no new syntax and for every element type (P6). The cost: until `var` exists, the nine carry and MAC chains named in the issue stay hand-written. |
| `while` with a state list: `while (i: usize = 0; i < n) body` (F5 of an earlier draft) | It is `var` with `while (cond) : (step)` in a second spelling, and the language would have to keep both. It also had no unrolled form: it could not be defined by a rewrite (G1) and existed only in stage 2. Counted loops do not need it (F3 over a range). Loops with an open condition stay `tail return` recursion until proposal 2. |
| `continue (a, b)` as the next-state statement | Same token shape as the `(A, B)` type. The body's value is the next state instead. |
| `inline for` segments in array literals | Redundant with F1 and F2. |
| Borrows, region handles and task handles as loop state | Not provable with a two-pass loop analysis (S1). See section 8 for the path. |
| `+=` in `with`, index and slice updates in `with` | As in the first proposal. F13 gives the library form. |
| `spawn worker(frozen_val)` with a hidden slot | The lifetime of a hidden slot against the scope is the central concurrency rule. It stays visible: `&binding`. |
| `region(p)` written into function types by default | Replaced by the coercion rule F12. |
| `@zeroize` inside `deinit` | Clears a copy. Replaced by F11. |
| `pub const wipe_on_drop = true;` as a new marker declaration | A misspelled marker is silently ignored. It is a header option (F14). The eight existing marker declarations are not removed: they keep working and warn. |
| State list after the loop header, `: (acc = init)` | That position is Zig's step clause, which proposal 2 brings back. The state list is inside the header instead (S8). |
| `io: ?std.Io = null` with a changing error set | As in the first proposal. |

## 8. The issue's examples in the revised language

```gig
pub fn sub(self: Fe, other: Fe) Fe {
    return carryFold32(for (self.limbs, TWO_P_LIMBS, other.limbs) |a, two_p, b| a + two_p - b);
}

fn recombineKaratsuba(p0: [15]u64, p1: [15]u64, p2: [15]u64) Fe {
    return carryFold64(.{
        ..(for (0..7) |i| p0[i] + p1[i] + (p2[i + 8] - p0[i + 8])),
        p0[7] + p1[7],
        ..(for (0..7) |i| p1[i + 8] + (p2[i] - p0[i]) + p2[i + 8]),
        p2[7] - p0[7],
    });
}

pub fn scalarMulIo(self: Element, scalar: Scalar, io: std.Io) std.Io.Cancelable!Element {
    try io.checkCancel();
    return for (acc: Element = .identity; 0..446) |step| next: {             // stage 2a
        const bit_idx: u9 = @intCast(445 - step);
        if ((bit_idx & 63) == 63) try io.yield();
        const dbl = acc.dbl();
        break :next dbl.ctSelect(dbl.add(self), scalar.bit(bit_idx));
    };
}

pub fn doubleScalarMulBase(
    io: std.Io,
    base_scalar: Scalar,
    point: Element,
    point_scalar: Scalar,
) std.Io.Cancelable!Element {
    try io.checkCancel();
    return scope(io) sum: {
        const r_base, const r_point = try join .{                // `try` inside the scope: an error cancels
            spawn Element.scalarMulBaseIo(base_scalar, io),
            spawn Element.scalarMulIo(point, point_scalar, io),
        };
        break :sum r_base.add(r_point);                          // the scope's own label: drains
    };
}
```

Bounded waves without a dedicated construct. At most four tasks are unjoined at any time, because each wave
is joined before the next is spawned:

```gig
pub fn multiScalarMul(
    io: std.Io,
    points: []Element,
    scalars: []Scalar,
) (BatchError || std.Io.Cancelable)!Element {
    if (points.len != scalars.len) return error.LengthMismatch;
    return scope(io) total: {
        break :total for (acc: Element = .identity; 0..(points.len + 3) / 4) |n| wave: {   // stage 2a
            const i = n * 4;
            switch (@min(4, points.len - i)) {
                inline 1...4 => |w| {
                    const terms = try join (for (0..w) |k|
                        spawn points[i + k].scalarMulIo(scalars[i + k], io));
                    break :wave for (sum: Element = acc; terms) |t| sum.add(t);
                },
                else => @panic("wave size"),
            }
        };
    };
}
```

The loop counts waves, so it needs neither `while` nor a variable.

This replaces `multiScalarMul`, `multiScalarMulWave` and `msmWave4/3/2`, about 88 lines in the issue's count.

**Borrowed state later.** A loop over a shrinking slice (`rest = rest[1..]`) needs state that carries a
borrow. One rule would admit it without a fixed-point analysis: the origin of every next-state value must be
contained in the merged origin of the initial values. The loop then cannot bring a new borrow source into its
state, and the merged origin is an invariant. That is new logic on the origin lattice, and it is not part of
this proposal.

## 9. What is assumed, not verified

Nothing was run. These points carry the argument and should be the first tests:

1. A binding's drop scope runs when a later statement in the same block exits early. A3, J1 and S6 rest on it.
2. `const x0, const x1 = move arr;` works for an owned array as it does for the owned pair in
   `test/gig/behavior/owned_value_rebound_with_move_in_branch.gig`.
3. An array literal of moved bindings, `.{ move e0, move e1 }`, is accepted for owned elements.
4. `inline 1...4 => |w|` prongs behave as in Zig.
5. Stage 2a: the checker accepts compiler-generated stores of plain values into a slot inside a loop, as it
   does for the `for` index.
6. Stage 2b: a move out of a slot at the start of an iteration and a store into it at the end pass the
   two-pass loop analysis without a "moved" report.
7. `arrayWith` with an owned element type destroys its elements twice (stage 0, item 1). The guard is right
   in either case.
8. What `with` does today with the old value of a replaced owned field (stage 0, item 3).
9. A `break :blk v` out of a plain block is checked against the block's depth whenever `v` carries a borrow
   (`Check.zig:1873` and the handler of `br`). A8 rests on it. The loop forms do not: they exclude borrows
   (A7, S1).
10. The list of eight marker names in F14 is complete. It was found by comparing the names that the compiler
    looks up by string with those of Zig 0.17.1 (`795edf75`).
11. P6 rests on proposal 2 as it is written today: a loop body may assign to an outer `var` of plain type
    (its L1), and an owned `var` may be reassigned in a loop (its L2). If those rules change, the scan
    pattern has to be looked at again.

## 10. Tests that each stage owes

| Stage | Must be rejected | Must run correctly |
|---|---|---|
| 0 | owned element type in the four `std.mem` array helpers | early exit in a literal destroys the prefix once; `with` destroys a replaced owned field once |
| 1, F1 and F2 | `break`/`continue` in the body; slice input; owned capture without `move`; element that borrows a capture; `..x` of an owned array; `..@splat` of an owned value; two inferred splats | `try` at element `k` destroys elements `0..k` once, in reverse order; owned map with `move arr`; comptime evaluation |
| 1, F3 | state type with a borrow, a region handle or a task handle; unlabeled `continue`; a task borrowing a state binding; a state list in a `while` header; `while (c) : (step)` stays rejected as today | fold equal to the hand-written chain; owned state destroyed once on `break` and on `try` |
| 1, F6 | aggregate `join` outside the handles' scope; `must_consume` result behind a fallible element | all tasks are spawned before the first `join`; an error with `try` cancels on scope exit; with `catch` the scope keeps running and drains |
| 1, F7 | update expression whose borrow of the target reaches the result; update expression that moves the target | failing update leaves the target owned and destroyed once |
| 1, F14 | an unknown option; an option on the wrong kind of type | every existing marker test passes with the header spelling and the same diagnostic; each old spelling still has its effect and warns; a type with both spellings is at least as restricted; `@hasDecl` with an old name answers correctly for a header-spelled type |
| 2a | nothing new from source (the `region` check at `repeat` is an internal assertion) | the same program gives the same result unrolled and as a loop |
| 2b | as stage 1 for F3, on the loop form | owned state destroyed once on every exit; no drop flag on a slot |
| 3, F11 | `.wipe_on_drop` type with `deinit` | the place reads as zero after destruction (checked from `unsafe` test code) |

## 11. Estimate

| Part | Risk to memory safety or structured concurrency |
|---|---|
| Stage 0 | None. It only adds guards and tests. |
| Stage 1 | Low. The checker is unchanged and judges the expanded program like hand-written code. The risk is a wrong expansion that is still a legal program with another meaning. |
| F14 | Low. Old spellings keep their effect (H4), so no marker can stop applying during the change. What is new is the warning facility and the compatibility answers of H5. |
| Stage 2a | Low to medium. No rule is added, but compiler-generated stores in a loop become common. |
| Stage 2b | Medium. Four rules in the checker's loop handling. It should get a review round like the earlier audits. |
| F11 | Low for memory safety. Its security claim is limited by W3. |
| F12 | Low if R1 uses the shared predicate. It is optional. |

Stage 1 alone covers element-wise maps, folds of up to 64 steps and paired joins. Loops over run-time
lengths and the wave pattern need stage 2a. Loops that carry an owned buffer need stage 2b. The limb-and-carry
chains of `field.gig` and `scalar.gig` are no longer covered by this proposal: they wait for local `var`
(P6).
