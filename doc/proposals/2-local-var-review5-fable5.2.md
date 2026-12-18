# Local `var`: review of the implementation of stages A0 and A

| | |
|---|---|
| Subject | Stage A0, commit `e497711e` ("audit: tighten ownership checks and unsafe boundaries"), and stage A, commit `9711bb82` ("epic: add locally-mutable `var`s"). Both implement plan v8, [2-local-var-revised4-fable5.2.md](2-local-var-revised4-fable5.2.md). |
| Earlier documents | Reviews [1](2-local-var-review-fable5.2.md), [2](2-local-var-review2-fable5.2.md), [3](2-local-var-review3-fable5.2.md) and [4](2-local-var-review4-fable5.2.md) |
| Result | A patch with four fixes and eight tests, [2-local-var-review5-fable5.2.patch](2-local-var-review5-fable5.2.patch), and the generator of the random programs, [2-local-var-review5-fable5.2.gen.py](2-local-var-review5-fable5.2.gen.py) |
| Author | Claude Fable 5.2 |
| Date | 2026-12-18 |
| Compiler state | `9711bb82`, working tree clean. "The current compiler" below is a copy of `zig-out/bin/gig`, which was built after the last change to `src/` and `lib/`. "The patched compiler" is a private build of the same sources with the patch applied. "The compiler before A0" is a private build of `136dadbd`. |
| Evidence | Programs that were compiled and run, on x86_64 Linux with the self-hosted backend. The four earlier reviews argued from the sources only. This one tests those arguments. Nothing in the checkout was changed or committed. |

## 1. Verdict

1. **Stage A does what plan v8 says, and its rules held against every program aimed at them.** Of 210
   hand-written programs that the rules must reject, none is accepted wrongly. About 7,200 random programs
   that assign, move, replace and destroy owned variables in loops and branches destroy every value exactly
   once. The repository suite passes, 571 of 571.
2. **Two defects of memory safety remain in safe code.** F1 comes with `var`. F2 is older than both stages
   and needs no `var`.
   - **F1**: an assignment can overwrite the sentinel of an array `[N:s]T`. A safe program then hands a
     string without its terminator to the kernel, which reads past the array.
   - **F2**: a coercion of an error union to another error set copies an owned payload. The value is
     destroyed twice. With `std.ArrayList` this is a double free, and in a second form a use after free.
     The same cause makes the checker reject correct loops.
3. **Two older defects lose a destructor.** Neither breaks memory safety. Both break "every owned value
   is destroyed once".
   - **F4**: after `const b = move x;` a borrow of `b` makes the checker count `b` as moved. `b` is never
     destroyed, and `move b` is rejected. This is the idiom that `var` invites: take the value out of a
     variable, look at it, put the next one back.
   - **F5**: an owned temporary that is only borrowed, as in `make().get()`, is never destroyed.
4. **One defect aborts the compiler.** F3: every call that passes a variadic argument, for example a call
   of `printf`, stops a compiler that is built with safety checks, as `zig-out/bin/gig` is.
5. **The patch fixes F1 to F4** and adds eight tests. F5 needs a rule of the language; section 3 gives my
   decision and why the patch does not carry it. Section 7 lists what verified the patch.
6. **Four statements of my fourth review did not hold when run**, among them the one I was most sure of
   (a double destruction through a destructuring) and the idiom I recommended in place of a rejected test
   (it ran into F4). Section 5 lists them next to the ones that held. Stage A0 was justified without
   them: 16 of its 24 new compile-error tests fail on the compiler before A0.
7. **What I recommend**: apply the patch; keep stage A as it is; make the rule of F5 a change of its
   own; keep stage B deferred. Section 4 has two smaller recommendations, on variadic functions written
   in Gig and on `unique` scalar types.

| Finding | Kind | Since | In the patch |
|---|---|---|---|
| F1 | Memory safety: the sentinel of `[N:s]T` can be overwritten | `9711bb82` (stage A) | Fixed, 3 tests |
| F2 | Memory safety: `error_cast` copies an owned value; correct loops are rejected | Before `136dadbd` | Fixed, 2 tests, and an assertion for the whole class |
| F3 | The compiler aborts on a call with a variadic argument | `9a55ef64` (2026-12-16) | Fixed, 1 test |
| F4 | A destructor never runs, and correct programs are rejected: `const b = move x;` followed by a borrow of `b` | Before `136dadbd` | Fixed, 2 tests |
| F5 | A destructor never runs: an owned temporary that is only borrowed | Before `136dadbd` | Not fixed; decision in section 3 |

## 2. What was run

"OK" for a random program means: it compiles, it runs its scenario with 48 seeds, and a log shows that every
owned value was destroyed exactly once.

| Check | Compiler | Result |
|---|---|---|
| Repository suite `test/gig` | current | 571 passed, 0 failed |
| 210 programs that must be rejected: a borrow kept across an assignment (46), owned values and second names (47), escapes from `scope` and `region` (26), tasks (12), moves (22), nested places (11), parameters and returns (5), every declaration form and block kind (18), the write gate (23) | current | 201 rejected; 8 accepted and correct at run time (my expectation was wrong: the value is moved and destroyed once); 1 accepted because its code runs only at compile time (N5) |
| 99 programs that must be accepted, with the output checked by hand in Debug and ReleaseFast | current | 94 accepted with the expected output; 5 rejected by design or by a strict rule (N4). An index out of bounds traps in every form of assignment in Debug, ReleaseFast and ReleaseSmall. |
| 83 programs that narrow down the findings or test claims of the earlier reviews | current, patched, before A0 | Sections 3 and 5 |
| 102 probes: instructions that may yield an owned value (45), variadic calls (10), the sentinel (3), forms of the coercion (7), a moved value bound to a name, temporaries and claims of review 4 (37) | current and patched | 71 give the same result on both compilers; 31 differ, each by one of the four fixes |
| Random programs, first grammar | current | Debug: 2,400 OK. ReleaseFast: 300 OK. |
| Random programs, full grammar (the delivered generator), seeds 0 to 2999 | current | Debug: 3,000 OK. ReleaseFast: 500 OK. ReleaseSafe: 301 OK. |
| Random programs, first version of the full grammar | current | 562 OK. 38 rejected: all are F2 in a loop. |
| Random programs with `--error-cast`, seeds 0 to 1199 | patched | 1,200 OK; 371 of them assign through the coercion |
| `gig fmt` on the hand-written programs and on 150 random programs | current | The formatter is idempotent and the verdict of the compiler does not change |
| A compiler with a trace in the fallback branch of the checker, over the suite, the `lib/std` tests and 1,500 programs | instrumented | The only instructions without a handler that yield an owned value: `wrap_errunion_err` and `error_cast` |

No program made the compiler panic in one of the assertions of stage A (I1a, I1b, "unrecorded store into
local variable slot"). Aborts were seen only for F3, for `@Pointer` (N6) and for `unique` scalar types (N2).

The random programs found F2 and nothing else. They never bind a moved value to a name and borrow it, and
they never borrow a temporary, so F4 and F5 passed them by. Both came from a program that I wrote to check
a sentence of my own fourth review (section 5).

## 3. Findings

### F1: an assignment can overwrite the sentinel of an array

The current compiler accepts this program. It has no `unsafe`. It creates a directory named `demo_SECRET!`:

```zig
const std = @import("std");
const W = extern struct { name: [4:0]u8, rest: [8]u8 };
pub fn main() !void {
    var w: W = .{ .name = .{ 'd', 'e', 'm', 'o' }, .rest = .{ 'S', 'E', 'C', 'R', 'E', 'T', '!', 0 } };
    w.name[4] = '_'; // overwrites the sentinel of `name`
    const p: [:0]u8 = &w.name; // length 4; the type promises a 0 at index 4
    try std.posix.mkdiratZ(std.posix.AT.FDCWD, p, 0o700);
}
```

The type `[:0]u8` promises a terminator. `std.posix.cstr` relies on it ("nothing is copied") and so do the
safe functions `mkdiratZ`, `openatZ`, `openZ`, `fstatatZ`, `unlinkatZ` and `memfd_createZ`. After the
assignment the kernel reads until it finds a zero byte somewhere behind the array. Here it finds the bytes
of the next field. With a local array it would read the stack.

- **Forms.** A plain assignment, a compound assignment (`w.name[4] += 1`), a nested place, a destructuring
  (`a[4], n = .{ 9, 2 }`) and an index known only at run time (`a[four()] = 9`, in all four build modes).
  At compile time the assignment is accepted and has no effect.
- **Cause.** `girGigPlaceCheckIdx` (`src/Sema.zig:38362`) takes the bound from the functions that read an
  element: `array_len + 1` for an array with a sentinel. Reading `a[len]` is fine. Before stage A no safe
  code could write there, because safe code could not assign to an element at all.
- **Fix.** The bound for an assignment is `array_len`. An index that is known at compile time and equals
  the length gives `cannot assign to the sentinel of '[4:0]u8'`. An index known at run time traps with
  "index out of bounds", also in the release modes. Reading the sentinel still works.
- **Decision.** The assignment is rejected always: also in `unsafe` code and also when the assigned value
  equals the sentinel. A place of a variable ends before the sentinel (P2). Options not taken: to accept
  a value that is known at compile time to equal the sentinel (a rule with a special case and no use), and
  to accept the assignment in `unsafe` code (such code can write through a raw pointer, and then the
  pointer cast marks the spot).

### F2: a coercion to another error set copies an owned value

```zig
fn mk(f: bool, id: u32) !unique Buf { ... }    // inferred error set
const t = mk(false, 1);
const w: anyerror!unique Buf = t;               // prints "drop 1" twice at the end of the block
```

The coercion is one instruction, `error_cast`. The checker has no handler for it. The fallback branch
(`src/Gig/Check.zig:3899`) links a result to its operands only when the type holds a borrow. For an owned
value it does nothing: `w` is a new owned value and `t` stays one.

- **Forms that destroy twice.** A named source bound to a new name: a `const` or `var` with a type,
  `@as(anyerror!unique Buf, t)`, `@errorCast(t)`, and an assignment `e = t` to a variable. A source that
  is passed on at once (`take(t)`, `return t`, `const w: anyerror!unique Buf = mk(false, 1)`) is destroyed
  once.
- **With the heap.** With `std.ArrayList(u32)` in place of `Buf` the first form ends in "DebugAllocator:
  double free detected". The second form returns the copy and reads it:

  ```zig
  fn widen(a: std.mem.Allocator) anyerror!unique List {
      const t = build(a);
      const w: anyerror!unique List = t;
      return w; // `t` is destroyed here; the caller receives a list whose buffer is freed
  }
  ```

  `l.items()[1]` in the caller ends in a segmentation fault.
- **The same cause rejects correct programs.** In a loop the checker reports "use of moved unique value of
  type 'anyerror!unique Buf'" for `take(mk(false))` and for `e = mk(false)`. 38 of the first 600 random
  programs of the full grammar hit this.
- **Age.** The compiler before A0 shows both effects. `error_cast` occurs in 3 tests of the suite and 27
  times in the tests of `lib/std`.
- **Fix.** `error_cast` joins the group of casts (`bit_cast_safe`, `optional_payload` and the others),
  which links the result to the place of the operand. After it `t` counts as moved, the value is destroyed
  once, the loops are accepted, and a use of `t` after the coercion is "use of moved unique value".
- **The class.** F2 was possible because the fallback branch is silent for owned values. The patch adds an
  assertion there: an instruction without a handler must not yield an owned value that has parts (a
  struct, a union, an optional, an error union or an array), unless it is named in a list with the reason.
  The list has 12 instructions: two that take no owned operand, the four `*_with_overflow`, and six that
  Sema allows only in `unsafe` code (the atomic builtins, inline assembly, `@cVaArg`). I went through all
  163 instructions without a handler to make this list, and the 45 probes of such instructions give the
  same result on both compilers. The assertion follows the style of I1a and I1b of stage A. It is the
  counterpart of `conservativeOperandOrigin`, which closes the same gap for borrows.
- **Decision.** A compiler panic, not a compile error: the condition is a missing case in the compiler,
  and the programmer cannot act on it. Scalars and vectors are left out, because arithmetic on them makes
  new values and N2 shows that `unique` scalars are not a finished part of the language. Option not taken:
  to treat every owned operand of such an instruction as moved. It would be the better rule, but it is a
  change to the checker that this round could not verify.

### F3: a call with a variadic argument aborts the compiler

```zig
extern fn printf(fmt: [*:0]raw u8, ...) c_int;
...
_ = printf(fmt, @as(c_int, 7));   // panic: reached unreachable code
```

- **Cause.** A loop over all arguments in `analyzeCallImpl` (`src/Sema.zig:7207`, added by `9a55ef64`)
  asks `paramIsComptime(i)` also for an argument that has no parameter. The function asserts
  `i < param_types.len` (`src/InternPool.zig:2224`). The same question is asked at `src/Sema.zig:7026` when
  the variadic argument has an owned type, for example `unique u32`.
- **Effect.** A compiler built with safety checks aborts. A compiler built without them reads a bit that is
  zero and goes on. The suite passes, so no test of it makes such a call.
- **Fix.** Both places ask only for arguments that have a parameter. `printf` then prints its argument.
- **Decision.** The fix is in the patch although it is outside proposal 2: it is two lines, stage A0
  touched the same builtins, and without it C functions like `printf` cannot be called.

### F4: a moved value that is bound to a name and borrowed is never destroyed

```zig
const x = Buf.init(1);
const b = move x;
inspect(&b);            // the block ends, and `deinit` of the value never runs
```

```zig
var x: unique Buf = Buf.init(1);
while (i < 3) : (i += 1) {
    const b = move x;
    inspect(&b);
    x = next(move b);   // error: use of moved unique value of type 'unique Buf'
}
```

- **Forms.** The source of the `move` may be a constant, a variable, a field, a parameter or a capture.
  The borrow may be `&b`, a method with `&self` (`b.get()`) or a field read (`b.id`). Without the borrow
  both programs are right. With `const b = Buf.init(1);` in place of the `move` they are right as well.
- **Cause.** To take a reference to a constant, Sema copies the value into a slot. The checker treats the
  slot as another name of the value (`is_const_spill`, `src/Gig/Check.zig:2576`), with one exception: when
  the value is the result of `move` or `freeze`, the store counts as a move into the slot. That leaves
  the place of `b` moved. The marker that destroys `b` at the end of its scope finds a moved place and
  does nothing, and `move b` is a use of a moved value. The slot has no marker of its own.
- **Not a memory error.** I tried to turn the wrong state into a second destruction (assign `x` again,
  then `move b`, then assign `x` once more). The three programs of this kind are rejected.
- **Age.** The compiler before A0 does the same (tested with constants; it has no `var`). No code in
  `lib/std` has this form:
  `const val = move ...` occurs twice, in `lib/std/sync.gig`, and `val` is not borrowed there.
- **Fix.** The exception is removed. The result of `move` is a place of its own, like the result of a
  call, and the slot is another name of it. The suite, the tests of `lib/std`, the 392 hand-written
  programs and the 1,200 random programs give the same results with and without the exception. The 21
  programs of this form that the current compiler gets wrong are right with the patch: each value is
  destroyed once.

### F5: an owned temporary that is only borrowed is never destroyed

```zig
for (0..3) |i| {
    sum += Buf.init(@intCast(i)).get();   // three values, no `deinit`
}
sum += Buf.init(7).id;                    // the same
_ = Buf.init(9);                          // destroyed; `discard_drops_temporary.gig` tests this case
```

- **Cause.** A value gets its destruction from the name it is bound to, or from `_ =`. A temporary has
  neither. For `get(self: &Buf)` Sema copies it into a slot and passes the address. Nothing marks the
  slot.
- **Age.** The compiler before A0 does the same. The patch does not change it.
- **Decision.** Reject it: "an owned temporary is only borrowed and would never be destroyed; bind it to
  a `const`". By the behaviour above, such a value has no drop marker, and the slot is a copy of it. I
  did not write this check. The rule adds nothing to the language, it turns a silent loss into one line
  of code, and it is the kind of advice the checker gives elsewhere ("write `move` where it is bound").
- **Option not taken.** Destroy the temporary at the end of the statement. It is what a reader from Rust
  or C++ expects, but it needs a new rule: how long a borrow of a temporary may live, for example in
  `const s = make().items();`. That is a proposal of its own.
- **Why the patch does not carry it.** I did not measure how much code in `lib/std` and in the tests has
  this form. The rule must come with that number and with the rewrite of those places.

## 4. Notes: not defects of memory safety

- **N1. A variadic function written in Gig cannot read its arguments.** `@cVaArg`, `@cVaCopy` and
  `@cVaEnd` want a `*VaList`. No expression has this type: `&ap` is `&VaList`, a `*raw VaList` is refused
  ("expected type '*lang.VaListX86_64', found '*raw lang.VaListX86_64'"), `@ptrCast(&ap)` has no result
  type, and `var ap` with `&ap` is "local variable is never mutated". The three tests `c_va_*` of stage A0
  stop at the `unsafe` gate and do not reach this. Recommendation: the three builtins take `*raw VaList`,
  like every other mutation through a pointer in `unsafe` code.
- **N2. `unique` on a scalar type is accepted and is not consistent.** `const a: unique u32 = n` is accepted
  in safe code. `a + 1` has the type `u32`, the sum of two `@Vector(2, unique u32)` keeps `unique`, and
  `@addWithOverflow` returns `struct { unique u32, u1 }`. Three programs abort the current compiler: a
  cast and a widening of a `unique u32` in one function (`InternPool.get` reached from
  `Type.maxIntScalar`), and two with `@enumFromInt` to a `unique` enum ("TODO" in `Zcu.typeSrcLoc`). No
  such value has a destructor, so I found no path to a memory error. Recommendation: Sema rejects `unique`
  on integers, floats, `bool` and vectors.
- **N3. `@atomicLoad` through a safe reference copies an owned value in `unsafe` code**, while the plain
  load `r.*` through the same reference is rejected there. Both are `unsafe` code; the two should agree.
- **N4. Strict rules.** `x = x` is "use of moved unique value", while `x = blk: { break :blk x; }` is
  accepted and correct. `while (o) |v| { consume(move v); o = ...; }` is rejected (X3c);
  `while (move o) |v|` is the form that works. The elements of an array are one place also for constant
  indices: `const r = &a[0]; a[1] = 5;` is rejected, and the suite pins this
  (`local_var_borrow_live_array_index_coarsened`). A variable that holds a borrow of its own field cannot
  be assigned as a whole, because the loan is live at the assignment.
- **N5. Code that runs only at compile time is not checked by X3.** A capture that is kept across an
  assignment is accepted when the function is evaluated at compile time. The evaluator has its own
  checks: three programs that read a stale payload this way get a compile error. I found no wrong result.
- **N6. `@Pointer(...)` aborts the compiler** ("std.lang is corrupt"). `lib/std/meta.gig` has a note on it.
  The compiler before A0 does the same.
- **N7. Two messages.** An assignment to a field of a struct that has a raw pointer field
  (`list.len = 99` on a `std.ArrayList`) is rejected with "initializing a struct with a raw pointer field
  requires an 'unsafe' block". The rule is right (P3); the word "initializing" is not. And when a use by
  name moves a variable inside a branch, the error points at the declaration, not at the use.

## 5. Claims of the earlier reviews, checked by running

Review 4 ends with a list of programs that decide what the reviews could only argue (its section 5).

| Claim | Source | Result |
|---|---|---|
| Safe code can write through a pointer: `@memset(@constCast(&c), 0)`, and `@memset` on a raw slice outside `unsafe` | V6-G3 (Gemini), confirmed in review 4 | **Holds.** The compiler before A0 accepts both. The current compiler rejects both. |
| The two programs that carry V6-G2 do not reach a defect | Review 4, T1 | **Holds.** Both destroy once before A0. |
| The defect behind V6-G2 is reached through a destructuring after `&pair[0]`: "the destructor runs twice" | Review 4, section 2.2 | **Does not hold.** Four variants destroy once before A0. I traced an instruction path that the compiler does not take. |
| `if (opt) \|*p\| consume(move p.*);` destroys twice | V4-G1, taken over in review 4 (T2) | **Does not hold in this form.** The compiler before A0 rejects the program. A0 closed other forms (the row on stage A0). |
| A labeled `switch` whose prong moves the capture and continues gives a false "use of moved value" | Review 4, on V6-G5b | **Does not hold.** The program compiles and runs before A0. |
| `while (c) { const b = x; inspect(&b); x = next(move b); }` is rejected, as X3c demands | Review 4, T3 | **Holds.** |
| "The program that runs is `const b = move x;`" | Review 4, T3 | **Did not hold on the current compiler**: F4 rejects it. It holds with the patch. |
| The two programs of V6-G1 are rejected by X3c | Review 4, section 2.1 | **Holds.** The suite pins one of them (`local_var_second_name_ref_to_copy`). |
| `@ptrCast(&x)` to a raw pointer is rejected for a moved `x` and for `&s.len`; a variable written through the raw door is read back correctly with `-OReleaseFast` | Review 4, section 5, item 9 | **Holds.** |
| Stage A0 closes real defects | Plan v8, section 11 | **Holds.** Of the 24 compile-error tests that A0 added, the compiler before A0 accepts 16: the gates on `@constCast`, `@volatileCast`, `@memcpy`, `@memmove` and `@memset`, a payload destroyed twice or used after `deinit`, a conditional move before a tail return, and literals of `Dir`, `File` and `Child`. It rejects 5 as the current one does, and 3 (`c_va_*`) for another reason. |
| `@Pointer` can abort the compiler | Review 4 | **Holds**, before and after A0 (N6). |

Review 4 said of a trace in the response it reviewed: "what reading is worth without a run". Four rows of
this table show that the sentence applies to my reading as well. All five findings of this round came
from programs, and none was in a review.

## 6. The implementation against plan v8

- **As planned.** The "never assigned" check in AstGen (V3). The raw door as a cast of the reference to
  the variable (U1). The rules for an assignment while a borrow, a task or a second name is live (X3a,
  X3b, X3c, C1). The write gate (W1 to W3). The rules for places (P2 to P4). The order of an assignment
  (A1) with one store per commit, and the right-hand side typed by the place. The assertions I1a and I1b.
- **Beyond the plan.** A place may go through a mutable raw pointer inside `unsafe` code
  (`p.*.field = v`). Such an assignment is not recorded as a commit of a variable. This fits section 5.1
  of the plan: it is the raw door, and `unsafe` code answers for it.
- **Tests.** Stage A adds or changes 53 files under `test/gig`, stage A0 28. I did not compare them line
  by line with the table in section 13 of the plan. The hand-written groups of this round were laid out
  along the rows of that table. Tail calls are missing (section 8).

## 7. The patch

`git apply doc/proposals/2-local-var-review5-fable5.2.patch` on `9711bb82`. It changes 2 source files
(38 lines added, 16 removed) and adds 8 tests (369 lines).

| File | Change |
|---|---|
| `src/Sema.zig`, `girGigPlaceCheckIdx` | F1: the bound of an assignment to an element is the length without the sentinel |
| `src/Gig/Check.zig`, group of casts | F2: `error_cast` links its result to the place of its operand |
| `src/Gig/Check.zig`, fallback branch | F2: the assertion for instructions without a handler |
| `src/Sema.zig`, `analyzeCallImpl`, 2 places | F3: no `comptime` question for a variadic argument |
| `src/Gig/Check.zig`, store handler | F4: the slot of a borrowed constant is another name of the value, also for the result of `move` |
| `test/gig/compile_errors/local_var_p2_sentinel_elem.gig`, `local_var_p2_sentinel_elem_nested.gig` | F1 at compile time |
| `test/gig/memory_safety/local_var_sentinel_index_runtime.gig` | F1 with an index known at run time |
| `test/gig/compile_errors/error_cast_copy_then_move_rejected.gig` | F2: the source is moved by the coercion |
| `test/gig/behavior/error_cast_owned_single_drop.gig` | F2: 11 values, each destroyed once, also in a loop and in release mode |
| `test/gig/memory_safety/c_variadic_call.gig` | F3: `snprintf` with two variadic arguments |
| `test/gig/behavior/move_to_const_then_borrow_single_drop.gig` | F4: 11 values in 8 forms, each destroyed once, also in release mode |
| `test/gig/compile_errors/move_to_const_borrow_then_use_after_move.gig` | F4: the fix does not accept a use after `move b` |

What verified it, all with the final patched compiler and empty caches:

| Check | Result |
|---|---|
| `zig fmt --check` on the two source files, `gig fmt --check` on the eight tests | Clean |
| Repository suite with the eight tests | 579 passed, 0 failed (the 571 tests of the repository and the 8 new ones) |
| `gig test lib/std/std.gig` | Passes (exit 0) |
| The eight tests on the current compiler | 7 fail (6 wrong verdicts or outputs, 1 compiler abort). The eighth passes on both: it pins what the fix of F4 must keep rejecting. |
| The 392 hand-written programs, verdict against the current compiler | 16 differences, all intended: 5 sentinel programs and 1 use after the coercion are now rejected; 10 loops with the coercion are now accepted |
| 1,200 random programs with `--error-cast` | 1,200 OK |
| The 102 probes | 31 differ from the current compiler: 6 variadic calls no longer abort, 2 sentinel programs are rejected or trap, 2 forms of the coercion destroy once, 21 programs of F4 are accepted or destroy once |

Two things went wrong on the way, and the checks above found both. The first form of the assertion was too
wide: it turned six `unsafe` programs that the current compiler accepts (atomic builtins, inline assembly
and `@ptrFromInt` with an owned type) into compiler panics. The list of 12 instructions in F2 is the
result. And my test for F3 first sat in `test/gig/behavior`, where the runner does not read `// FLAGS:`.

## 8. Limits of this round

- One target, x86_64 Linux, and the self-hosted backend. The C backend ran only through the tests of the
  suite that ask for it.
- Tail calls could not be tested: this backend does not support them on this target.
- The random programs have owned values, moves, loops, `switch`, `try` and destructuring. They have no
  borrows, regions or tasks. Those rules were tested by the hand-written groups only (84 programs). F4
  and F5 show the price: both need a borrow.
- The generator writes only programs that it expects the compiler to accept. A rule that is too weak
  shows in it only as a value destroyed twice or never.
- F5 is described, not measured: I do not know how often `lib/std` borrows an owned temporary.
- Stage B is not implemented and not covered.
- The scratch trees of this round are outside the repository and are not part of the result. The generator
  reproduces the 4,200 programs of the full grammar byte for byte; the first grammar was a subset of it and
  is not delivered.
