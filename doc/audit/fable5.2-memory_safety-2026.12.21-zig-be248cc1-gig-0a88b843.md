# Memory safety and structured concurrency: audit and fixes

Date: 21 December 2026. Auditor: Claude Fable 5.2.

Code audited: commit `0a88b843` ("audit and fix proposal 1 implementation round 2"). The fixes described here
were made on top of that commit and are in commit `afaa5af2`.

## Summary

Gig promises that a program without `unsafe` cannot corrupt memory, cannot let a task outlive its `scope`, and
cannot race on shared data. This audit found five ways to break those promises. Each was reproduced with a
program that the compiler of `0a88b843` accepts, each is fixed in the compiler, and each has regression tests.

| # | Problem | Effect before the fix | Fixed in |
|---|---|---|---|
| 1 | A type marked `.interior_mutable` counted as `Sync` unless it happened to hold a raw pointer | data race in safe code: four tasks counted to 2,259,064 instead of 8,000,000 | `Sema.gigValidateSyncImpl` |
| 2 | A `region(x)` clause on a function whose result holds only a raw pointer was ignored | a view of a local outlived the local | `Check.checkRegionClauseHasCarrier`, `Type.containsEncapsulatedRawPtr` |
| 3 | `@errorReturnTrace()` returned a mutable, non-raw pointer with no lifetime | safe code wrote into another function's live local array; reads of a dead frame; segfault on a finished task's stack | `Sema.getErrorReturnTrace` |
| 4 | The deprecated spelling of the concurrency markers made a type `Sync` without the field-access rules of the header spelling | a safe reader saw a half-updated value 92,556 times in one run | `Sema.gigConcurrencyMarkers` |
| 5 | An owned value of an interior-mutable type was two objects: `&self` methods wrote one, the destructor and the next owner got the other | the destructor ran on the state from before every write: an owning type leaked its live block and held a stale one | `Sema.gig_owner_slots`, `Lowerer.remapRef` |

Problems 3 and 5 are the most serious. Problem 3 gives safe code a write through a dangling pointer. Problem 5
affects every owned type that keeps mutable state in place and is bound to a `const` or passed as a parameter.

No hole was found in the core of the checker: moves, borrows, region and frame escapes, task handles, task
argument lifetimes and tail calls rejected every program that was tried against them (see "What held").

Results on the final tree: the `test/gig` suite passes with 700 tests (684 before, plus 16 new), and
`gig test lib/std/std.gig` passes as it did before. Twelve of the sixteen new tests fail with the
compiler of `0a88b843`; the other four are the positive halves of the new rules.

## How the audit was done

1. `src/Gig/Check.zig` was read (all of it except about 80 lines of layout helpers), together with the type
   predicates it relies on (`src/Type.zig`), the `spawn`/`Send`/`Sync` analysis and the marker lookups in
   `src/Sema.zig`, and the parts of `src/Gig/Lower.zig` that expand drops and wipes and rewrite operands.
2. 229 programs without `unsafe` at the point of the suspected violation were compiled and, where they
   compiled, run. A problem counts as confirmed only if such a program was accepted and showed the effect.
3. Every fix was built, checked against its own programs, and then against the whole suite and the unit tests
   of the standard library, both run with empty caches.

Not covered: the `unsafe` code in `lib/std` (the word is on 1,316 lines in 77 files) was not audited line by
line. Only `std.sync`, the `std.Io` backends, `std.Io.fiber.ClaimSlot`, the interior-mutable readers and
writers, `mem.OwnedSlice` and the `Scope`/`Task` declarations were read, for their signatures, fields and
markers. The LLVM back end is not linked into this build, so
nothing here was run through it. Only Linux x86_64 was run.

## The problems

### 1. `.interior_mutable` was `Sync` by default

```gig
const Counter = struct(.interior_mutable) {
    n: u64,
    pub fn bump(self: &Counter) void {
        unsafe { const p: *raw Counter = @ptrCast(@constCast(self)); p.n = p.n + 1; }
    }
};
...
scope(th.io()) {            // four OS threads
    _ = spawn work(&c, 2000000);   // accepted
    ...
}
```

`gigValidateSyncImpl` rejected raw pointers and non-frozen owned values, and nothing else. A type that
declares that it is written through `&self` passed as long as none of its fields was a raw pointer. The same
held for a container-level `const` of such a type. The library knew: eight of its types carry a field
`_unsync: [0]*raw u8` whose only purpose is to fail this check.

**Fix.** A struct or union with the `.interior_mutable` marker (either spelling) that does not declare
`.unsafe_sync` (or a conditional form of it) is not `Sync`: sharing it between tasks, or declaring it as a
container-level `const`, requires `unsafe`. The fields are checked first, so the existing diagnostics for raw
pointers are unchanged. A copy of such a value can still be handed to a task.

Tests: `compile_errors/interior_mutable_not_sync_spawn_rejected.gig`, `..._frozen_rejected.gig`,
`..._global_rejected.gig`, `concurrency/interior_mutable_unsafe_sync_shared.gig`.

### 2. A `region(...)` clause that the checker could not keep

```gig
const View = struct { p: *raw u32, pub fn get(self: View) u32 { return unsafe(self.p.*); } };
fn view(x: &u32) region(x) View { return unsafe(.{ .p = @ptrCast(@constCast(x)) }); }

const v = blk: { const y: u32 = make(5); break :blk view(&y); };   // accepted
v.get()                                                             // reads the dead `y`
```

The checker attaches an origin to a value only if its type holds a borrow or a task handle
(`computeCallReturnOrigin` returns `.static` otherwise, and the `ret` check is skipped). `View` holds neither,
so the clause that its author wrote had no effect on either side of the call.

**Fix.** A non-empty `region(...)` clause on a function whose result type holds a raw pointer inside a struct
or union, and no borrow and no task handle, is a compile error. It is reported at the function and at a call
through a function pointer type that carries the clause. The message names the remedy: a zero-length borrow
field (`_borrowed: [0]&T = .{}`), which is what `mem.OwnedSlice`, `lang.TaskWith` and `sync.LockToken` already
use. With that field the program above is rejected with the usual escape error. Result types that hold no
pointer (a generic `Key` that is `u64`) and bare raw pointers are not affected.

Tests: `compile_errors/region_clause_raw_only_result_rejected.gig`,
`..._fn_pointer_raw_only_result_rejected.gig`, `..._phantom_borrow_view_escape_rejected.gig`,
`behavior/region_clause_result_carriers.gig`.

### 3. `@errorReturnTrace()` handed out a writable pointer into a stack frame

The builtin had the type `?*lang.StackTrace`: a mutable pointer that is not raw. Safe code could assign through
it (`trace.index = 12345;` compiled), and the checker gave the pointer no origin. The trace lives in the frame
of the nearest caller with a calling convention of its own: the program entry, the entry of a task, or any user
function with `callconv`.

```gig
noinline fn getTrace(n: u64) callconv(.c) @TypeOf(@errorReturnTrace()) {
    fails() catch {};
    return @errorReturnTrace();          // pointer into this frame
}
noinline fn victim(t: @TypeOf(@errorReturnTrace())) u64 {
    var a: [1024]u64 = @splat(1);
    if (t) |tr| tr.index = 0xdead;       // lands in `a`
    ... sum of `a` ...                   // 58028 instead of 1024
}
```

A task that returned the pointer through `join` gave its parent a pointer into a stack that is unmapped or
reused when the task ends (segmentation fault in the test program).

**Fix.** The result type is `?*raw std.lang.StackTrace`. The pointer can be passed on, and every access through
it requires `unsafe`, as does calling a function that takes or returns it. No expression has a mutable pointer
type that is not raw (rule W2 of the local `var` plan). The one use in the library (`lang.returnError`) is
inside `unsafe` and needed no change.

Tests: `compile_errors/error_return_trace_safe_deref_rejected.gig`,
`memory_safety/error_return_trace_escapes_frame.gig`, `behavior/error_return_trace_in_unsafe.gig`.

### 4. The deprecated marker spelling kept the permission and dropped the restrictions

A type with `.interior_mutable` and `.unsafe_sync` in its header may be shared between tasks, and in exchange
safe code outside its file may not read its compound fields, may not borrow its plain fields, and reads its
scalar fields atomically. The three functions that enforce this looked only at the header options. A type that
declares the same markers in its body (`pub const interior_mutable = true;`,
`pub unsafe fn unsafeSync() void {}`) was shared like the other and had none of the restrictions. This is the
case that rule H4 of proposal 1 names: an old spelling that is reported and then ignored makes the type less
restricted.

`memory_safety/legacy_sync_marker_field_read_rejected.gig` holds a pair that its methods update under a lock.
A reader in another file read `p.words` directly and saw the two halves differ 92,556 times in three million
reads.

**Fix.** `gigConcurrencyMarkers` returns the markers of a struct type from the header options and from the
body declarations. `gigLoadStructFieldPtr`, `gigCheckConcurrentNonAtomicFieldRead` and
`gigCheckInteriorMutableFieldBorrow` use it.

Tests: `memory_safety/legacy_sync_marker_pair_type.gig` (the type, used correctly),
`..._field_read_rejected.gig`, `..._field_borrow_rejected.gig`.

### 5. An owned value of an interior-mutable type was two objects

A `const` binding and a parameter are values. `&x` is the address of a slot that Sema fills with the value the
first time the address is needed. For a type with interior-mutable state in place, methods that take `&self`
write the slot. Everything that used the binding by value still used the original value:

```gig
const a = Cell.init(10);   // owned, `.interior_mutable`, with `deinit`
a.bump();
a.bump();
a.get()                    // 12
// end of scope: `deinit` received n = 10
```

The same held for `move a` (the new owner got 10), for a parameter (`c.bump()` in the callee, destructor saw
the argument), for `return c` after a bump, for a self tail call, for a value captured from an optional, and
for a second name (`const b = a;` gave `b` a slot of its own, so `a.bump()` and `b.bump()` wrote different
objects). `behavior/interior_mutable_owner_single_state.gig` printed
`const:12/10|param:31/30|moved:40/40|alias:51/50|…` before the fix.

For a type that owns what its fields point to, this is not only a wrong number.
`memory_safety/interior_mutable_owner_stale_destructor.gig` grows a heap block through `&self`; its destructor
received the empty value the binding was created with, so the live block was never freed. (If `init` allocated
a first block, the destructor would free it after `push` had already replaced and freed it. That variant was
not run.)

No type in `lib/std` is affected in a memory-unsafe way today. Of its twelve interior-mutable types, the owned
ones either keep their state behind a pointer (`sync.Mutex`) or have a destructor that does nothing
(`Io.Threaded`, `Io.FiberBackend`); the ones with state in place (`Writer.Fixed`, `Reader.Fixed`, `Reader.Fd`
and others) are copyable and own nothing.

**Fix.** When a `ref` instruction takes the address of an owned run-time value whose type holds
interior-mutable state in place, Sema records the slot as the place where the value lives
(`Sema.gig_owner_slots`, filled in `gigNoteOwnerSlot`). AstGen places that instruction directly after the one
that defines the value, so the slot exists wherever the value does. From then on:

- another `&` of the value yields the same slot (`analyzeRef`), so second names share it;
- the destructor runs on the slot (`emitGigDropImpl` emits the drop through the slot pointer);
- every later use of the value reads the slot at that point. `Lowerer.remapRef` inserts the `load` in front of
  the instruction that uses the value. This covers `move`, returns, arguments, fields of literals, payload
  captures, destructuring and wrapping into an optional. The store that fills the slot and debug instructions
  are left alone.

The checker needed no change: it already treats the slot as an alias of the value's place, rejects a use after
a move, and rejects a move while a borrow is alive, which is what makes reading the slot at the use correct.

Tests: `behavior/interior_mutable_owner_single_state.gig` (thirteen binding forms),
`memory_safety/interior_mutable_owner_stale_destructor.gig`.

## What changes for programs

- Sharing an `.interior_mutable` type between tasks, or declaring a container-level `const` of one, needs
  `.unsafe_sync` on the type or `unsafe` at the use.
- A `region(...)` clause needs a result type that holds a borrow. A view over a raw pointer gets a zero-length
  borrow field.
- `@errorReturnTrace()` is `?*raw std.lang.StackTrace`.
- A type that still declares `interior_mutable` and `unsafeSync` in its body has the field-access rules of the
  header spelling.
- An owned interior-mutable value keeps the state its `&self` methods wrote when it is moved or destroyed.

`doc/gig-keywords.md` and `doc/gig-vs-zig.md` describe these rules. One stale sentence in
`doc/gig-keywords.md` was corrected on the way: `std.lang.Region` has `alloc`, `create` and `dupe`, and no
`dupeZ` or `allocator`.

## What held

These areas were attacked and no accepted program broke a guarantee:

- **References and `var`**: assignment while borrowed, slices of variable arrays, references to block, loop,
  `inline for` and comptime-branch locals stored in outer variables, payload pointer captures, loop-carried
  borrows, references to temporaries, references through two and three levels of pointers and through helper
  functions.
- **Regions**: escapes through variables, struct fields, labeled blocks, loops, tasks and fold state.
- **Tasks**: borrowed arguments that end before the scope, moves of a borrowed value inside the scope, handles
  leaving the scope through variables, wrappers, references and labeled breaks, double `join`, handles
  captured by another `spawn`, spawning `unsafe` and `extern` functions, tasks borrowing a `var` directly,
  through a helper and through a capture.
- **Return summaries and `region(...)`**: function pointers with narrower clauses, generic parameter
  remapping, functions with 17 and 70 parameters.
- **The `unsafe` boundary**: pointer casts, `@memcpy`/`@memset`, integer-pointer conversions, untagged unions,
  `@fieldParentPtr`, `extern`, many-pointers from slices, `@call`, coercion of an `unsafe fn`.
- **Lowering**: self tail calls with swapped and owned arguments and drop flags, `wipe_on_drop` copies.
- **Run time**: a frame larger than a task stack faults on the guard page (the x86_64 back end probes).

## Limits that remain

- **A copyable interior-mutable `const` is copied as the value it was bound with.** `const b = a;`, passing `a`
  by value and returning it do not include what `&self` methods wrote to `a` since its declaration. Only owned
  values are read from their slot. This is not a memory-safety problem: a copyable type owns nothing, and the
  copy is a state the object was in. It is surprising (a `Writer.Fixed` that is returned by value after
  writing arrives empty), and the mechanism of problem 5 could be extended to it; `const b = a;` would then
  have to make a copy at that point, which it does not do today for any type.
- **The `_unsync: [0]*raw u8` fields in `lib/std`** (eight types in `Io/Reader.gig` and `Io/Writer.gig`) are no
  longer needed for soundness. They were left in place: tests expect the raw-pointer diagnostic they produce.
- **`@setFloatMode(.optimized)` is accepted in safe code.** It is harmless on the back ends that run here. With
  LLVM it sets fast-math flags, under which a NaN is undefined behaviour. Not verified, because LLVM is not
  linked.
- **`for (move arr) |c|` with `c.method()` in the body** is rejected for an array of owned values ("cannot move
  or copy unique value … out of array or slice by index"). This is a rejection of a correct program, not a
  hole, and it was there before.

## Verification

| Check | Result |
|---|---|
| `test/gig` suite, compiler of `0a88b843`, empty caches | 684 passed, 0 failed |
| `test/gig` suite, final tree, empty caches | 700 passed, 0 failed |
| The 16 new tests with the compiler of `0a88b843` | 12 fail, 4 pass (the positive halves) |
| `gig test lib/std/std.gig`, final tree | exit 0; prints the same four `DebugAllocator` lines as with the compiler of `0a88b843` |
| `zig fmt --check` on the changed `src/` files, `gig fmt --check` on the new tests | clean |

The compiler was built from the checkout with `zig build -Dno-lib`, with its cache and prefix outside the
repository. Each suite run used a copy of the binary and new cache directories.

Afterwards `zig-out/bin/gig` was rebuilt from the final tree with `zig build -Dno-lib`, and the suite was run
once more against a byte-identical copy of that binary: 700 passed, 0 failed.

## Files changed

- `src/Sema.zig`: `gigValidateSyncImpl` (1); `getErrorReturnTrace` (3); `gigConcurrencyMarkers` and its three
  users (4); `gig_owner_slots`, `girRef`, `gigNoteOwnerSlot`, `analyzeRef`, `emitGigDropImpl`,
  `girValidateConst` (5).
- `src/Type.zig`: `containsEncapsulatedRawPtr` (2).
- `src/Gig/Check.zig`: `checkRegionClauseHasCarrier`, called from `run` and `computeCallReturnOrigin` (2).
- `src/Gig/Lower.zig`: `remapRef`, `readsOwnerSlots`, `insertSlotReads`, `rewriteSlice` (5).
- `doc/gig-keywords.md`, `doc/gig-vs-zig.md`.
- 16 new files under `test/gig/` (7 in `compile_errors`, 3 in `behavior`, 1 in `concurrency`, 5 in
  `memory_safety`).
